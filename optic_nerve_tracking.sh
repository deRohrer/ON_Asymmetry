#!/usr/bin/env bash
set -Eeuo pipefail

: "${ON_SUBJECT_DIR:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_SUBJECT_ID:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_AEYE_OUTPUT_DIR:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_MAX_STREAMLINES:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_MAX_SEEDS:?Run this stage via optic_nerve_pipeline.sh}"

# The same subject-space grid is used for seeding, exclusions, and track maps.
SUBJECT_ID="$ON_SUBJECT_ID"
DMRI_DIR="$ON_SUBJECT_DIR/dMRI"
SUBJECT_OUT="$DMRI_DIR/Optic_Nerve"
AEYE_OUTPUT_DIR="$ON_AEYE_OUTPUT_DIR"
MAX_STREAMLINES="$ON_MAX_STREAMLINES"
MAX_SEEDS="$ON_MAX_SEEDS"
STREAMLINE_THRESHOLD="$(awk -v target="$MAX_STREAMLINES" '
    BEGIN {
        threshold = int(target / 100)
        if (target % 100) threshold++
        printf "%.0f", threshold
    }
')"
FOD_IMAGE="$DMRI_DIR/nomask_wmfod.mif"
T1_IMAGE="$DMRI_DIR/T1.nii"

for input in "$FOD_IMAGE" "$T1_IMAGE" \
    "$SUBJECT_OUT/filled_chiasm_mask.mif" \
    "$SUBJECT_OUT/inner_mask.mif" \
    "$SUBJECT_OUT/exclusion_mask.mif"; do
    [[ -f "$input" ]] || { printf 'Error: Missing tracking input: %s\n' "$input" >&2; exit 1; }
done
for tool in tckgen tckinfo tckmap mrcalc mrmath mrstats; do
    command -v "$tool" >/dev/null 2>&1 \
        || { printf 'Error: Required MRtrix command not found: %s\n' "$tool" >&2; exit 1; }
done

cd -- "$SUBJECT_OUT"

[[ ! -e optic_tracks_mask.mif ]] \
    || { printf 'Error: Total tracking mask already exists; move old or partial outputs before rerunning\n' >&2; exit 1; }

side_outputs() {
    local side="$1"
    printf '%s\n' \
        "${side}_optic_tracks_${MAX_STREAMLINES}.tck" \
        "${side}_optic_tracks_${MAX_STREAMLINES}_reverse.tck" \
        "${side}_optic_tracks_${MAX_STREAMLINES}.mif" \
        "${side}_optic_tracks_${MAX_STREAMLINES}_reverse.mif" \
        "mean_filter_${side}_optic_tracks_${MAX_STREAMLINES}.mif"
}

# Never combine leftovers from an earlier or partial run with new tracks.
for side in right left; do
    while IFS= read -r output; do
        [[ ! -e "$output" ]] \
            || { printf 'Error: Existing %s-side tracking output: %s; move old or partial outputs before rerunning\n' \
                "$side" "$SUBJECT_OUT/$output" >&2; exit 1; }
    done < <(side_outputs "$side")
done

require_nonempty_tractogram() {
    local tractogram="$1"
    local count
    if ! count="$(tckinfo -quiet -count "$tractogram" \
        | awk '/actual count in file:/ { print $NF }')"; then
        printf 'Error: Could not read streamline count from %s\n' "$tractogram" >&2
        return 1
    fi
    if [[ ! "$count" =~ ^[0-9]+$ ]] || ((count == 0)); then
        printf 'Error: No streamlines were accepted for %s (seed-attempt cap: %s)\n' \
            "$tractogram" "$MAX_SEEDS" >&2
        return 1
    fi
}

require_nonempty_mask() {
    local mask="$1"
    local count
    if ! count="$(mrstats "$mask" -ignorezero -output count | tr -d '[:space:]')"; then
        printf 'Error: Could not read non-zero voxel count from %s\n' "$mask" >&2
        return 1
    fi
    if [[ ! "$count" =~ ^[0-9]+$ ]] || ((count == 0)); then
        printf 'Error: No voxels remain in streamline mask %s after thresholding\n' \
            "$mask" >&2
        return 1
    fi
}

# Each side is tracked in both directions. -select is the accepted-streamline
# target; -seeds independently caps attempts per invocation. The default cap is
# 7,500,000,000; an explicit value of 0 means unlimited.
track_side() {
    local side="$1"
    local roi="${side}_optic_nerve_ROI.mif"
    local exclusion="$AEYE_OUTPUT_DIR/${side}_${SUBJECT_ID}_excl.mif"
    local forward="${side}_optic_tracks_${MAX_STREAMLINES}.tck"
    local reverse="${side}_optic_tracks_${MAX_STREAMLINES}_reverse.tck"
    local forward_map="${side}_optic_tracks_${MAX_STREAMLINES}.mif"
    local reverse_map="${side}_optic_tracks_${MAX_STREAMLINES}_reverse.mif"
    local mean_mask="mean_filter_${side}_optic_tracks_${MAX_STREAMLINES}.mif"

    for input in "$roi" "$exclusion"; do
        [[ -f "$input" ]] \
            || { printf 'Error: Missing %s-side tracking input: %s\n' "$side" "$input" >&2; return 1; }
    done

    if ! tckgen "$FOD_IMAGE" \
        -algorithm ifod2 \
        -seed_unidirectional \
        -seed_image "$roi" \
        -include filled_chiasm_mask.mif \
        -exclude inner_mask.mif \
        -select "$MAX_STREAMLINES" "$forward" \
        -seeds "$MAX_SEEDS" -stop -cutoff 0.01 -minlength 15 -maxlength 120 \
        -exclude exclusion_mask.mif \
        -exclude "$exclusion"; then
        printf 'Error: Forward tracking failed for %s optic nerve\n' "$side" >&2
        return 1
    fi
    require_nonempty_tractogram "$forward" || return 1

    if ! tckgen "$FOD_IMAGE" \
        -algorithm ifod2 \
        -seed_unidirectional \
        -seed_image filled_chiasm_mask.mif \
        -include "$roi" \
        -exclude inner_mask.mif \
        -select "$MAX_STREAMLINES" "$reverse" \
        -seeds "$MAX_SEEDS" -stop -cutoff 0.01 -minlength 15 -maxlength 120 \
        -exclude exclusion_mask.mif \
        -exclude "$exclusion"; then
        printf 'Error: Reverse tracking failed for %s optic nerve\n' "$side" >&2
        return 1
    fi
    require_nonempty_tractogram "$reverse" || return 1

    if ! tckmap "$forward" -template "$T1_IMAGE" "$forward_map" \
        || ! tckmap "$reverse" -template "$T1_IMAGE" "$reverse_map"; then
        printf 'Error: Failed to create directional density maps for %s optic nerve\n' "$side" >&2
        return 1
    fi

    # Average directions first, then retain voxels meeting 1% of the target.
    if ! mrmath "$forward_map" "$reverse_map" mean - | \
        mrcalc - "$STREAMLINE_THRESHOLD" -lt 0 - -if "$mean_mask"; then
        printf 'Error: Failed to average and threshold density maps for %s optic nerve\n' "$side" >&2
        return 1
    fi
    require_nonempty_mask "$mean_mask" || return 1
}

successful_sides=()
for side in right left; do
    if [[ " ${ON_SKIP_TRACK_SIDES:-} " == *" $side "* ]]; then
        printf 'Skipping %s-side tracking because its Aeye output was marked stale during cohort preflight.\n' \
            "$side" >&2
        continue
    fi
    if track_side "$side"; then
        successful_sides+=("$side")
    else
        printf 'Skipping %s-side tracking; the other side will still be processed.\n' "$side" >&2
        rm -f -- \
            "${side}_optic_tracks_${MAX_STREAMLINES}.tck" \
            "${side}_optic_tracks_${MAX_STREAMLINES}_reverse.tck" \
            "${side}_optic_tracks_${MAX_STREAMLINES}.mif" \
            "${side}_optic_tracks_${MAX_STREAMLINES}_reverse.mif" \
            "mean_filter_${side}_optic_tracks_${MAX_STREAMLINES}.mif"
    fi
done

((${#successful_sides[@]} > 0)) \
    || { printf 'Error: Neither optic nerve produced a usable tracking mask\n' >&2; exit 1; }

# The total mask is the union of whichever side-specific masks succeeded.
if ((${#successful_sides[@]} == 2)); then
    mrcalc \
        "mean_filter_right_optic_tracks_${MAX_STREAMLINES}.mif" \
        "mean_filter_left_optic_tracks_${MAX_STREAMLINES}.mif" \
        -or optic_tracks_mask.mif -datatype bit
else
    side="${successful_sides[0]}"
    mrcalc "mean_filter_${side}_optic_tracks_${MAX_STREAMLINES}.mif" \
        0 -neq optic_tracks_mask.mif -datatype bit
    printf 'Warning: Only the %s optic nerve has a usable tracking mask; continuing with that side.\n' "$side" >&2
fi

echo '------------------------------------------------------------'
echo 'optic_track finished.'
echo "Date: $(date)"
echo '------------------------------------------------------------'
