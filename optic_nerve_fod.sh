#!/usr/bin/env bash
set -Eeuo pipefail

: "${ON_SUBJECT_DIR:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_DWI_IMAGE:?Run this stage via optic_nerve_pipeline.sh with --dwi-image}"

DMRI_DIR="$ON_SUBJECT_DIR/dMRI"
DWI_IMAGE="$DMRI_DIR/$ON_DWI_IMAGE"

[[ -f "$DWI_IMAGE" ]] \
    || { printf 'Error: Missing coregistered DWI image: %s\n' "$DWI_IMAGE" >&2; exit 1; }

for tool in dwi2response dwi2mask mredit mrinfo dwi2fod mtnormalise dwi2tensor; do
    command -v "$tool" >/dev/null 2>&1 \
        || { printf 'Error: Required MRtrix command not found: %s\n' "$tool" >&2; exit 1; }
done

SHELL_BVALUES="$(mrinfo "$DWI_IMAGE" -shell_bvalues)"
SHELL_COUNT="$(awk '{ count += NF } END { print count + 0 }' <<< "$SHELL_BVALUES")"
HAS_BZERO="$(awk '{ for (i = 1; i <= NF; i++) if ($i == 0) found = 1 } END { print found + 0 }' <<< "$SHELL_BVALUES")"
if (( SHELL_COUNT < 3 )) || [[ "$HAS_BZERO" != 1 ]]; then
    printf 'Error: DWI must have at least three distinct b-value shells including b=0 for three-tissue MSMT-CSD; found %s\n' \
        "${SHELL_BVALUES:-none}" >&2
    exit 1
fi

cd -- "$DMRI_DIR"

# Refuse to mix outputs from a previous or partial run with new estimates.
for output in \
    wm.txt gm.txt csf.txt voxels.mif dwi_mask.mif nomask_dwi.mif \
    nomask_wmfod.mif nomask_gm.mif nomask_csf.mif \
    nomask_wmfod_norm.mif nomask_gm_norm.mif nomask_csf_norm.mif \
    nomask_check_factors.txt nomask_check_norm.mif nomask_check_mask.mif \
    tensor.mif; do
    [[ ! -e "$output" ]] \
        || { printf 'Error: DWI preparation output already exists: %s; move old or partial outputs before rerunning\n' "$DMRI_DIR/$output" >&2; exit 1; }
done

# Estimate the three-tissue response functions and a whole-brain DWI mask.
dwi2response dhollander \
    "$DWI_IMAGE" wm.txt gm.txt csf.txt \
    -voxels voxels.mif
dwi2mask "$DWI_IMAGE" dwi_mask.mif

# The original workflow estimates FODs without a brain mask. Create the
# full-volume mask required by mtnormalise while retaining dwi_mask.mif.
read -r DWI_X_SIZE _ <<< "$(mrinfo "$DWI_IMAGE" -size)"
[[ "$DWI_X_SIZE" =~ ^[1-9][0-9]*$ ]] \
    || { printf 'Error: Could not read a valid DWI x-dimension from %s\n' "$DWI_IMAGE" >&2; exit 1; }
ALL_X_SLICES="$(seq -s, 0 "$((DWI_X_SIZE - 1))")"
mredit -plane 0 "$ALL_X_SLICES" 1 dwi_mask.mif nomask_dwi.mif

# Estimate unmasked multi-tissue FODs, then normalize all tissue compartments
# using the full-volume mask, matching the original cohort workflow.
dwi2fod msmt_csd \
    "$DWI_IMAGE" \
    wm.txt nomask_wmfod.mif \
    gm.txt nomask_gm.mif \
    csf.txt nomask_csf.mif

mtnormalise \
    nomask_wmfod.mif nomask_wmfod_norm.mif \
    nomask_gm.mif nomask_gm_norm.mif \
    nomask_csf.mif nomask_csf_norm.mif \
    -mask nomask_dwi.mif \
    -check_factors nomask_check_factors.txt \
    -check_norm nomask_check_norm.mif \
    -check_mask nomask_check_mask.mif

# Generate the tensor image consumed by the later diffusion-metric stage.
dwi2tensor "$DWI_IMAGE" tensor.mif

printf 'DWI preparation complete for %s\n' "$ON_SUBJECT_DIR"
