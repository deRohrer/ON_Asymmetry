#!/usr/bin/env bash
set -Eeuo pipefail

: "${ON_SUBJECT_DIR:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_DWI_IMAGE:?Run this stage via optic_nerve_pipeline.sh with --dwi-image}"

DMRI_DIR="$ON_SUBJECT_DIR/dMRI"
DWI_IMAGE="$DMRI_DIR/$ON_DWI_IMAGE"

[[ -f "$DWI_IMAGE" ]] \
    || { printf 'Error: Missing coregistered DWI image: %s\n' "$DWI_IMAGE" >&2; exit 1; }

for tool in dwi2response dwi2mask mrinfo dwi2fod dwi2tensor; do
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
    wm.txt gm.txt csf.txt voxels.mif dwi_mask.mif \
    nomask_wmfod.mif nomask_gm.mif nomask_csf.mif \
    tensor.mif; do
    [[ ! -e "$output" ]] \
        || { printf 'Error: DWI preparation output already exists: %s; move old or partial outputs before rerunning\n' "$DMRI_DIR/$output" >&2; exit 1; }
done

# Estimate the three-tissue response functions and the DWI-derived brain mask.
dwi2response dhollander \
    "$DWI_IMAGE" wm.txt gm.txt csf.txt \
    -voxels voxels.mif
dwi2mask "$DWI_IMAGE" dwi_mask.mif

# Estimate multi-tissue FODs without a mask so the optic-nerve regions remain
# available for tracking outside the DWI-derived brain mask.
dwi2fod msmt_csd \
    "$DWI_IMAGE" \
    wm.txt nomask_wmfod.mif \
    gm.txt nomask_gm.mif \
    csf.txt nomask_csf.mif

# Generate the tensor image consumed by the later diffusion-metric stage.
dwi2tensor "$DWI_IMAGE" tensor.mif

printf 'DWI preparation complete for %s\n' "$ON_SUBJECT_DIR"
