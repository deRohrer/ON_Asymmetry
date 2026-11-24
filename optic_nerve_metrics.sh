#!/usr/bin/env bash
set -Eeuo pipefail

: "${ON_SUBJECT_DIR:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_SUBJECT_ID:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_MAX_STREAMLINES:?Run this stage via optic_nerve_pipeline.sh}"

DMRI_DIR="$ON_SUBJECT_DIR/dMRI"
SUBJECT_OUT="$DMRI_DIR/Optic_Nerve"
MAX_STREAMLINES="$ON_MAX_STREAMLINES"
TENSOR_IMAGE="$DMRI_DIR/tensor.mif"
FOD_IMAGE="$DMRI_DIR/nomask_wmfod_norm.mif"
T1_IMAGE="$DMRI_DIR/T1.nii"

# Stop before invoking MRtrix if a preceding stage or prepared input is absent.
for input in "$TENSOR_IMAGE" "$FOD_IMAGE" "$T1_IMAGE" \
    "$SUBJECT_OUT/mean_filter_right_optic_tracks_${MAX_STREAMLINES}.mif" \
    "$SUBJECT_OUT/mean_filter_left_optic_tracks_${MAX_STREAMLINES}.mif" \
    "$SUBJECT_OUT/optic_tracks_mask.mif"; do
    [[ -f "$input" ]] || { printf 'Error: Missing metrics input: %s\n' "$input" >&2; exit 1; }
done
for tool in mrgrid tensor2metric fod2fixel fixel2voxel mrstats; do
    command -v "$tool" >/dev/null 2>&1 \
        || { printf 'Error: Required MRtrix command not found: %s\n' "$tool" >&2; exit 1; }
done

cd -- "$SUBJECT_OUT"

# Metrics and tract masks are compared in T1 space, so regrid both upstream
# diffusion images to the same template before calculating voxelwise values.
mrgrid \
  "$TENSOR_IMAGE" \
  regrid \
  -template "$T1_IMAGE" \
  ../regrid_tensor.mif

mrgrid \
  "$FOD_IMAGE" \
  regrid \
  -template "$T1_IMAGE" \
  ../regrid_nomask_wmfod_norm.mif

# Calculate FA and radial diffusivity (RD) within each mask and their union.
tensor2metric \
  -mask "mean_filter_right_optic_tracks_${MAX_STREAMLINES}.mif" \
  -fa right_fa.mif \
  -rd right_rd.mif \
  ../regrid_tensor.mif

# Compute FA and RD for left optic nerve mask
tensor2metric \
  -mask "mean_filter_left_optic_tracks_${MAX_STREAMLINES}.mif" \
  -fa left_fa.mif \
  -rd left_rd.mif \
  ../regrid_tensor.mif

# Compute FA and RD for combined optic nerve mask
tensor2metric \
  -mask optic_tracks_mask.mif \
  -fa total_fa.mif \
  -rd total_rd.mif \
  ../regrid_tensor.mif

# fod2fixel calculates apparent fibre density per fixel; sum those fixel
# values into voxels for the regional summary maps.
fod2fixel \
  -mask "mean_filter_right_optic_tracks_${MAX_STREAMLINES}.mif" \
  -afd afd.mif \
  ../regrid_nomask_wmfod_norm.mif \
  right_optic_fixel
fixel2voxel right_optic_fixel/afd.mif sum right_afd.mif

# Compute AFD for left optic nerve mask
fod2fixel \
  -mask "mean_filter_left_optic_tracks_${MAX_STREAMLINES}.mif" \
  -afd afd.mif \
  ../regrid_nomask_wmfod_norm.mif \
  left_optic_fixel
fixel2voxel left_optic_fixel/afd.mif sum left_afd.mif

# Compute AFD for combined optic nerve mask
fod2fixel \
  -mask optic_tracks_mask.mif \
  -afd afd.mif \
  ../regrid_nomask_wmfod_norm.mif \
  total_optic_fixel
fixel2voxel total_optic_fixel/afd.mif sum total_afd.mif

# The fixel directories are intermediate products; retain the derived voxel
# maps and remove only those known temporary directories.
rm -r right_optic_fixel left_optic_fixel total_optic_fixel

# Extract non-zero means so background voxels do not contribute to the CSV.
mean_nonzero() {
    mrstats "$1" -output mean -ignorezero | tr -d '[:space:]'
}

right_fa_mean=$(mean_nonzero right_fa.mif)
left_fa_mean=$(mean_nonzero left_fa.mif)
total_fa_mean=$(mean_nonzero total_fa.mif)
right_rd_mean=$(mean_nonzero right_rd.mif)
left_rd_mean=$(mean_nonzero left_rd.mif)
total_rd_mean=$(mean_nonzero total_rd.mif)
right_afd_mean=$(mean_nonzero right_afd.mif)
left_afd_mean=$(mean_nonzero left_afd.mif)
total_afd_mean=$(mean_nonzero total_afd.mif)

printf '%s\n' \
  'RIGHT_OPTIC_FA,LEFT_OPTIC_FA,TOTAL_OPTIC_FA,RIGHT_OPTIC_RD,LEFT_OPTIC_RD,TOTAL_OPTIC_RD,RIGHT_OPTIC_AFD,LEFT_OPTIC_AFD,TOTAL_OPTIC_AFD' \
  > optic_tensor.csv
# Write one header and one summary row for this subject (replacing any prior
# summary at this path).
printf '%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
  "$right_fa_mean" "$left_fa_mean" "$total_fa_mean" \
  "$right_rd_mean" "$left_rd_mean" "$total_rd_mean" \
  "$right_afd_mean" "$left_afd_mean" "$total_afd_mean" \
  >> optic_tensor.csv


echo '------------------------------------------------------------'
echo 'optic_metrics finished.'
echo "Date: $(date)"
echo '------------------------------------------------------------'
