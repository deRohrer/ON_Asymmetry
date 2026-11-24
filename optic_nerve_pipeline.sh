#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# Keep help text and argument errors in one place so both run modes behave
# consistently.
usage() {
    cat <<'EOF'
Usage:
  bash optic_nerve_pipeline.sh --subject-dir DIR --stage STAGE [options]
  bash optic_nerve_pipeline.sh --all --subject-root DIR --dwi-image NAME [options]

Run one optic-nerve processing stage for a single subject, or use --all to
process a cohort sequentially. The full workflow runs in this order:
  fod           Estimate unmasked FODs and the tensor from a coregistered DWI.
  segmentation  Create optic-nerve ROIs and Aeye input images.
  Aeye          Run nnUNet and create exclusion masks (cohort mode only).
  tracking      Generate optic-nerve streamlines.
  metrics       Calculate FA, RD, and AFD after tracking.

Single-subject mode:
  --subject-dir DIR       Subject directory containing dMRI/
  --stage STAGE           fod, segmentation, tracking, or metrics

All-subject mode:
  --all                    Run the complete workflow for a cohort
  --subject-root DIR       Root containing subject directories with dMRI/
  --dwi-image NAME         Coregistered DWI filename in each subject's dMRI/
                          (required for --all and --stage fod)
  --aeye-image IMAGE       Docker image containing the Aeye nnUNet model
                          (default: jaimebarran/fw_gear_aeye:0.0.1)

Options:
  --subject-id ID         Subject label used in Aeye handoff filenames
                          (default: subject-directory name)
  --aeye-input-dir DIR    Aeye input directory
                          (default: SUBJECT_DIR/Aeye_input or ROOT/Aeye_input)
  --aeye-output-dir DIR   Aeye output directory
                          (default: SUBJECT_DIR/Aeye_output or ROOT/Aeye_output)
  --max-streamlines N     Accepted streamline target per side and direction
                          (default: 500; also pass to metrics if non-default)
  --max-seeds N           Maximum seed attempts per side and direction
                          (default: 7500000000; 0 = unlimited; tracking/all only)
  -h, --help              Show this help

The streamline target and seed-attempt cap are independent. If a positive
--max-seeds value is reached before the --max-streamlines target is met,
fewer streamlines may be generated. All-subject mode requires Docker with
NVIDIA GPU support. The coregistered DWI and its T1 reference must be prepared
before the workflow starts. Subjects that fail preflight or a subject-level
stage are skipped while other subjects continue; partial success exits nonzero.
A failure of the combined Aeye inference stops the cohort workflow.
EOF
}

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 2
}

SUBJECT_DIR=''
SUBJECT_ROOT=''
SUBJECT_ID=''
STAGE=''
DWI_IMAGE=''
DWI_IMAGE_OPTION_SET=false
AEYE_INPUT_DIR=''
AEYE_OUTPUT_DIR=''
AEYE_IMAGE='jaimebarran/fw_gear_aeye:0.0.1'
AEYE_IMAGE_OPTION_SET=false
RUN_ALL=false
MAX_STREAMLINES=500
MAX_SEEDS=7500000000
STREAMLINE_OPTION_SET=false
SEED_OPTION_SET=false

# Parse options here rather than relying on environment variables: this makes
# both single-subject and cohort runs reproducible from their command lines.
while (($#)); do
    case "$1" in
        --subject-dir|--subject-root|--subject-id|--stage|--dwi-image|--aeye-image|--aeye-input-dir|--aeye-output-dir|--max-streamlines|--max-seeds)
            (($# >= 2)) || fail "Missing value for $1"
            option="$1"
            value="$2"
            shift 2
            case "$option" in
                --subject-dir) SUBJECT_DIR="$value" ;;
                --subject-root) SUBJECT_ROOT="$value" ;;
                --subject-id) SUBJECT_ID="$value" ;;
                --stage) STAGE="$value" ;;
                --dwi-image) DWI_IMAGE="$value"; DWI_IMAGE_OPTION_SET=true ;;
                --aeye-image) AEYE_IMAGE="$value"; AEYE_IMAGE_OPTION_SET=true ;;
                --aeye-input-dir) AEYE_INPUT_DIR="$value" ;;
                --aeye-output-dir) AEYE_OUTPUT_DIR="$value" ;;
                --max-streamlines) MAX_STREAMLINES="$value"; STREAMLINE_OPTION_SET=true ;;
                --max-seeds) MAX_SEEDS="$value"; SEED_OPTION_SET=true ;;
            esac
            ;;
        --all)
            RUN_ALL=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fail "Unknown option: $1"
            ;;
    esac
done

[[ "$MAX_STREAMLINES" =~ ^[1-9][0-9]*$ ]] \
    || fail "--max-streamlines must be a positive integer"
[[ "$MAX_SEEDS" =~ ^[0-9]+$ ]] \
    || fail "--max-seeds must be a non-negative integer (0 means unlimited)"

if [[ "$RUN_ALL" == true ]]; then
    [[ -z "$STAGE" && -z "$SUBJECT_DIR" && -z "$SUBJECT_ID" ]] \
        || fail "--all cannot be combined with --stage, --subject-dir, or --subject-id"
    [[ -n "$SUBJECT_ROOT" ]] || fail "--subject-root is required with --all"
    [[ "$DWI_IMAGE_OPTION_SET" == true && -n "$DWI_IMAGE" ]] \
        || fail "--dwi-image is required with --all"
    [[ "$DWI_IMAGE" != */* && "$DWI_IMAGE" != "." && "$DWI_IMAGE" != ".." ]] \
        || fail "--dwi-image must be a filename inside each subject's dMRI/ directory"
    [[ -n "$AEYE_IMAGE" ]] || fail "--aeye-image must not be empty"
    [[ -d "$SUBJECT_ROOT" ]] || fail "Subject root does not exist: $SUBJECT_ROOT"
    SUBJECT_ROOT="$(cd -- "$SUBJECT_ROOT" && pwd)"
    command -v docker >/dev/null 2>&1 || fail "Docker is required for --all"
    command -v mrcalc >/dev/null 2>&1 || fail "MRtrix3 mrcalc is required for --all"

    # Aeye is run once on the combined cohort, so use shared directories by
    # default rather than placing its inputs and predictions per subject.
    AEYE_INPUT_DIR="${AEYE_INPUT_DIR:-$SUBJECT_ROOT/Aeye_input}"
    AEYE_OUTPUT_DIR="${AEYE_OUTPUT_DIR:-$SUBJECT_ROOT/Aeye_output}"
    mkdir -p -- "$AEYE_INPUT_DIR" "$AEYE_OUTPUT_DIR"
    AEYE_INPUT_DIR="$(cd -- "$AEYE_INPUT_DIR" && pwd)"
    AEYE_OUTPUT_DIR="$(cd -- "$AEYE_OUTPUT_DIR" && pwd)"

    failure_details=()
    record_subject_failure() {
        local subject_id="$1"
        local phase="$2"
        local reason="$3"
        failure_details+=("$subject_id [$phase]: $reason")
        printf 'Skipping %s during %s: %s\n' "$subject_id" "$phase" "$reason" >&2
    }

    report_subject_failures() {
        if ((${#failure_details[@]} > 0)); then
            printf '\nFailed or skipped subjects (%s):\n' "${#failure_details[@]}" >&2
            printf '  - %s\n' "${failure_details[@]}" >&2
        fi
    }

    shopt -s nullglob
    existing_aeye_inputs=("$AEYE_INPUT_DIR"/*.nii.gz)
    ((${#existing_aeye_inputs[@]} == 0)) \
        || fail "Aeye input directory already contains NIfTI images; move old inputs aside before starting a new cohort run"
    subject_dirs=()
    subject_ids=()
    for candidate in "$SUBJECT_ROOT"/*/; do
        [[ -d "${candidate}dMRI" ]] || continue
        subject_dir="${candidate%/}"
        subject_id="$(basename -- "$subject_dir")"
        missing_input=''
        for required_input in \
            "$subject_dir/dMRI/T1.nii" \
            "$subject_dir/dMRI/$DWI_IMAGE"; do
            if [[ ! -f "$required_input" ]]; then
                missing_input="$required_input"
                break
            fi
        done
        if [[ -n "$missing_input" ]]; then
            record_subject_failure "$subject_id" preflight "missing required input: $missing_input"
            continue
        fi

        existing_output=''
        for side in left right; do
            for existing in \
                "$AEYE_INPUT_DIR/${side}_${subject_id}_0000.nii.gz" \
                "$AEYE_OUTPUT_DIR/${side}_${subject_id}.nii.gz" \
                "$AEYE_OUTPUT_DIR/${side}_${subject_id}_excl.mif"; do
                if [[ -e "$existing" ]]; then
                    existing_output="$existing"
                    break 2
                fi
            done
        done
        if [[ -n "$existing_output" ]]; then
            record_subject_failure "$subject_id" preflight "existing Aeye output could be stale: $existing_output"
            continue
        fi

        subject_dirs+=("$subject_dir")
        subject_ids+=("$subject_id")
    done
    shopt -u nullglob
    if ((${#subject_dirs[@]} == 0)); then
        printf 'No eligible subjects with required inputs and clean Aeye outputs were found under %s\n' "$SUBJECT_ROOT" >&2
        report_subject_failures
        exit 1
    fi

    export ON_AEYE_INPUT_DIR="$AEYE_INPUT_DIR"
    export ON_AEYE_OUTPUT_DIR="$AEYE_OUTPUT_DIR"
    export ON_MAX_STREAMLINES="$MAX_STREAMLINES"
    export ON_MAX_SEEDS="$MAX_SEEDS"
    export ON_SUBJECT_ROOT="$SUBJECT_ROOT"
    export ON_DWI_IMAGE="$DWI_IMAGE"

    run_cohort_stage() {
        local stage="$1"
        local index
        local subject_id
        local -a next_subject_dirs=()
        local -a next_subject_ids=()
        shift
        for index in "${!subject_dirs[@]}"; do
            subject_id="${subject_ids[$index]}"
            printf '\n=== %s: %s ===\n' "$stage" "$subject_id"
            if ! bash "$SCRIPT_DIR/optic_nerve_pipeline.sh" \
                --subject-dir "${subject_dirs[$index]}" \
                --subject-id "$subject_id" \
                --stage "$stage" \
                --aeye-input-dir "$AEYE_INPUT_DIR" \
                --aeye-output-dir "$AEYE_OUTPUT_DIR" \
                "$@"; then
                record_subject_failure "$subject_id" "$stage" "stage command failed"
                if [[ "$stage" == segmentation ]]; then
                    # The input directory was empty before this run, so any
                    # partial case images for this failed subject are ours.
                    rm -f -- \
                        "$AEYE_INPUT_DIR/left_${subject_id}_0000.nii.gz" \
                        "$AEYE_INPUT_DIR/right_${subject_id}_0000.nii.gz"
                fi
                continue
            fi
            next_subject_dirs+=("${subject_dirs[$index]}")
            next_subject_ids+=("$subject_id")
        done
        subject_dirs=("${next_subject_dirs[@]}")
        subject_ids=("${next_subject_ids[@]}")
    }

    # Each phase keeps only subjects that completed the preceding phase.
    run_cohort_stage fod --dwi-image "$DWI_IMAGE"
    if ((${#subject_dirs[@]} > 0)); then
        run_cohort_stage segmentation
    fi

    # Segmentation should create exactly two input cases per eligible subject.
    # Drop individual cases that did not produce both images before inference.
    segmented_dirs=()
    segmented_ids=()
    for index in "${!subject_dirs[@]}"; do
        subject_id="${subject_ids[$index]}"
        missing_input=''
        for side in left right; do
            input_file="$AEYE_INPUT_DIR/${side}_${subject_id}_0000.nii.gz"
            if [[ ! -f "$input_file" ]]; then
                missing_input="$input_file"
                break
            fi
        done
        if [[ -n "$missing_input" ]]; then
            record_subject_failure "$subject_id" segmentation "missing Aeye input image: $missing_input"
            rm -f -- \
                "$AEYE_INPUT_DIR/left_${subject_id}_0000.nii.gz" \
                "$AEYE_INPUT_DIR/right_${subject_id}_0000.nii.gz"
            continue
        fi
        segmented_dirs+=("${subject_dirs[$index]}")
        segmented_ids+=("$subject_id")
    done
    subject_dirs=("${segmented_dirs[@]}")
    subject_ids=("${segmented_ids[@]}")

    if ((${#subject_dirs[@]} > 0)); then
        shopt -s nullglob
        aeye_inputs=("$AEYE_INPUT_DIR"/*.nii.gz)
        shopt -u nullglob
        expected_aeye_input_count=$((${#subject_dirs[@]} * 2))
        ((${#aeye_inputs[@]} == expected_aeye_input_count)) \
            || fail "Expected $expected_aeye_input_count Aeye input images for eligible subjects, found ${#aeye_inputs[@]}; check for unexpected files"

        printf '\n=== Aeye inference for cohort (%s subjects) ===\n' "${#subject_dirs[@]}"
        # Aeye is one cohort-level operation; a container failure stops later
        # stages because predictions may be incomplete or inconsistent.
        if ! docker run --rm --gpus all --shm-size=10gb \
            --volume "$AEYE_INPUT_DIR:/input:ro" \
            --volume "$AEYE_OUTPUT_DIR:/output" \
            --entrypoint nnUNet_predict \
            "$AEYE_IMAGE" \
            -i /input -o /output \
            -tr nnUNetTrainerV2 \
            -ctr nnUNetTrainerV2CascadeFullRes \
            -m 3d_fullres \
            -p nnUNetPlansv2.1 \
            -t Task313_Eye; then
            printf 'Aeye cohort inference failed; remaining cohort stages were not run.\n' >&2
            report_subject_failures
            exit 1
        fi

        tracking_dirs=()
        tracking_ids=()
        for index in "${!subject_dirs[@]}"; do
            subject_id="${subject_ids[$index]}"
            subject_failed=false
            for side in left right; do
                prediction="$AEYE_OUTPUT_DIR/${side}_${subject_id}.nii.gz"
                exclusion_mask="$AEYE_OUTPUT_DIR/${side}_${subject_id}_excl.mif"
                if [[ ! -f "$prediction" ]]; then
                    record_subject_failure "$subject_id" Aeye "missing prediction: $prediction"
                    subject_failed=true
                    break
                fi
                # Keep all non-background, non-eye-label voxels as the
                # exclusion region used by the original workflow.
                if ! mrcalc "$prediction" 0 -neq "$prediction" 3 -neq -and \
                    "$exclusion_mask" -datatype bit; then
                    record_subject_failure "$subject_id" Aeye "failed to create exclusion mask: $exclusion_mask"
                    subject_failed=true
                    break
                fi
            done
            if [[ "$subject_failed" == true ]]; then
                rm -f -- \
                    "$AEYE_OUTPUT_DIR/left_${subject_id}_excl.mif" \
                    "$AEYE_OUTPUT_DIR/right_${subject_id}_excl.mif"
                continue
            fi
            tracking_dirs+=("${subject_dirs[$index]}")
            tracking_ids+=("$subject_id")
        done
        subject_dirs=("${tracking_dirs[@]}")
        subject_ids=("${tracking_ids[@]}")
    fi

    if ((${#subject_dirs[@]} > 0)); then
        run_cohort_stage tracking --max-streamlines "$MAX_STREAMLINES" --max-seeds "$MAX_SEEDS"
    fi
    if ((${#subject_dirs[@]} > 0)); then
        run_cohort_stage metrics --max-streamlines "$MAX_STREAMLINES"
    fi

    if ((${#failure_details[@]} > 0)); then
        printf '\nCohort completed with %s successful and %s failed or skipped subject(s).\n' \
            "${#subject_dirs[@]}" "${#failure_details[@]}" >&2
        report_subject_failures
        exit 1
    fi
    printf '\nAll stages completed for %s subjects.\n' "${#subject_dirs[@]}"
    exit 0
fi

[[ -z "$SUBJECT_ROOT" && "$AEYE_IMAGE_OPTION_SET" == false ]] \
    || fail "--subject-root and --aeye-image can only be used with --all"
[[ -n "$SUBJECT_DIR" ]] || fail "--subject-dir is required"
[[ -n "$STAGE" ]] || fail "--stage is required"
case "$STAGE" in
    fod|segmentation|tracking|metrics) ;;
    *) fail "Invalid --stage '$STAGE' (choose fod, segmentation, tracking, or metrics)" ;;
esac
if [[ "$STAGE" == fod ]]; then
    [[ "$DWI_IMAGE_OPTION_SET" == true && -n "$DWI_IMAGE" ]] \
        || fail "--dwi-image is required with --stage fod"
    [[ "$DWI_IMAGE" != */* && "$DWI_IMAGE" != "." && "$DWI_IMAGE" != ".." ]] \
        || fail "--dwi-image must be a filename inside the subject's dMRI/ directory"
elif [[ "$DWI_IMAGE_OPTION_SET" == true ]]; then
    fail "--dwi-image can only be used with --stage fod or --all"
fi
if [[ "$STAGE" != tracking && "$STAGE" != metrics && "$STREAMLINE_OPTION_SET" == true ]]; then
    fail "--max-streamlines can only be used with --stage tracking or metrics"
fi
if [[ "$STAGE" != tracking && "$SEED_OPTION_SET" == true ]]; then
    fail "--max-seeds can only be used with --stage tracking"
fi

if [[ -z "$SUBJECT_ID" ]]; then
    SUBJECT_ID="$(basename -- "$SUBJECT_DIR")"
fi
[[ -n "$SUBJECT_ID" && "$SUBJECT_ID" != */* ]] || fail "Subject ID must be a non-empty filename component"

[[ -d "$SUBJECT_DIR" ]] || fail "Subject directory does not exist: $SUBJECT_DIR"
SUBJECT_DIR="$(cd -- "$SUBJECT_DIR" && pwd)"
[[ -d "$SUBJECT_DIR/dMRI" ]] || fail "Missing dMRI directory: $SUBJECT_DIR/dMRI"

AEYE_INPUT_DIR="${AEYE_INPUT_DIR:-$SUBJECT_DIR/Aeye_input}"
AEYE_OUTPUT_DIR="${AEYE_OUTPUT_DIR:-$SUBJECT_DIR/Aeye_output}"
mkdir -p -- "$AEYE_INPUT_DIR" "$AEYE_OUTPUT_DIR"
AEYE_INPUT_DIR="$(cd -- "$AEYE_INPUT_DIR" && pwd)"
AEYE_OUTPUT_DIR="$(cd -- "$AEYE_OUTPUT_DIR" && pwd)"

# Stage scripts share a small, explicit environment contract; their paths are
# resolved from this CLI rather than from the caller's working directory.
export ON_SUBJECT_DIR="$SUBJECT_DIR"
export ON_SUBJECT_ID="$SUBJECT_ID"
export ON_AEYE_INPUT_DIR="$AEYE_INPUT_DIR"
export ON_AEYE_OUTPUT_DIR="$AEYE_OUTPUT_DIR"
export ON_MAX_STREAMLINES="$MAX_STREAMLINES"
export ON_MAX_SEEDS="$MAX_SEEDS"
export ON_DWI_IMAGE="$DWI_IMAGE"

case "$STAGE" in
    fod)
        stage_script="$SCRIPT_DIR/optic_nerve_fod.sh"
        ;;
    segmentation)
        stage_script="$SCRIPT_DIR/optic_nerve_segmentation.sh"
        ;;
    tracking)
        stage_script="$SCRIPT_DIR/optic_nerve_tracking.sh"
        ;;
    metrics)
        stage_script="$SCRIPT_DIR/optic_nerve_metrics.sh"
        ;;
esac
[[ -f "$stage_script" ]] || fail "Missing stage script: $stage_script"

printf 'Running stage: %s\nSubject: %s (%s)\n' "$STAGE" "$SUBJECT_ID" "$SUBJECT_DIR"
bash "$stage_script"
