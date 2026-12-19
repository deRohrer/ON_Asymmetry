#!/usr/bin/env bash
set -Eeuo pipefail

: "${ON_SUBJECT_DIR:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_SUBJECT_ID:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_MAX_STREAMLINES:?Run this stage via optic_nerve_pipeline.sh}"

DMRI_DIR="$ON_SUBJECT_DIR/dMRI"
SUBJECT_OUT="$DMRI_DIR/Optic_Nerve"
MAX_STREAMLINES="$ON_MAX_STREAMLINES"
TENSOR_IMAGE="$DMRI_DIR/tensor.mif"
WM_FOD_IMAGE="$DMRI_DIR/nomask_wmfod.mif"
GM_FOD_IMAGE="$DMRI_DIR/nomask_gm.mif"
CSF_FOD_IMAGE="$DMRI_DIR/nomask_csf.mif"
DWI_MASK="$DMRI_DIR/dwi_mask.mif"
NORMALIZATION_MASK="$DMRI_DIR/on_dwi_mask.mif"
FOD_IMAGE="$DMRI_DIR/nomask_wmfod_norm.mif"
T1_IMAGE="$DMRI_DIR/T1.nii"
RIGHT_TRACK_MASK="$SUBJECT_OUT/mean_filter_right_optic_tracks_${MAX_STREAMLINES}.mif"
LEFT_TRACK_MASK="$SUBJECT_OUT/mean_filter_left_optic_tracks_${MAX_STREAMLINES}.mif"

# Stop before invoking MRtrix if a preceding stage or prepared input is absent.
for input in "$TENSOR_IMAGE" "$WM_FOD_IMAGE" "$GM_FOD_IMAGE" "$CSF_FOD_IMAGE" \
    "$DWI_MASK" "$T1_IMAGE" "$SUBJECT_OUT/optic_tracks_mask.mif"; do
    [[ -f "$input" ]] || { printf 'Error: Missing metrics input: %s\n' "$input" >&2; exit 1; }
done
AVAILABLE_SIDES=()
for side in right left; do
    track_mask="$SUBJECT_OUT/mean_filter_${side}_optic_tracks_${MAX_STREAMLINES}.mif"
    if [[ -f "$track_mask" ]]; then
        AVAILABLE_SIDES+=("$side")
    fi
done
((${#AVAILABLE_SIDES[@]} > 0)) \
    || { printf 'Error: No successful side-specific tracking masks found for metrics\n' >&2; exit 1; }

for tool in mrgrid mrcalc mtnormalise tensor2metric fod2fixel fixel2voxel mrstats; do
    command -v "$tool" >/dev/null 2>&1 \
        || { printf 'Error: Required MRtrix command not found: %s\n' "$tool" >&2; exit 1; }
done

cd -- "$SUBJECT_OUT"

# Build the normalization mask from the DWI-derived brain mask and only the
# optic-nerve track masks that were successfully generated.
normalization_outputs=(
    "$NORMALIZATION_MASK"
    "$DMRI_DIR/nomask_wmfod_norm.mif"
    "$DMRI_DIR/nomask_gm_norm.mif"
    "$DMRI_DIR/nomask_csf_norm.mif"
    "$DMRI_DIR/nomask_check_factors.txt"
    "$DMRI_DIR/nomask_check_norm.mif"
    "$DMRI_DIR/nomask_check_mask.mif"
)
for side in "${AVAILABLE_SIDES[@]}"; do
    normalization_outputs+=("$SUBJECT_OUT/${side}_dwi_normalization_mask.mif")
done
for output in "${normalization_outputs[@]}"; do
    [[ ! -e "$output" ]] \
        || { printf 'Error: FOD normalization output already exists: %s; move old or partial outputs before rerunning\n' "$output" >&2; exit 1; }
done

normalization_mask_args=("$DWI_MASK")
for side in "${AVAILABLE_SIDES[@]}"; do
    track_mask="$SUBJECT_OUT/mean_filter_${side}_optic_tracks_${MAX_STREAMLINES}.mif"
    regridded_mask="$SUBJECT_OUT/${side}_dwi_normalization_mask.mif"
    mrgrid "$track_mask" regrid \
        -template "$DWI_MASK" "$regridded_mask"
    normalization_mask_args+=("$regridded_mask" -or)
done
mrcalc "${normalization_mask_args[@]}" -datatype bit "$NORMALIZATION_MASK"

# Normalize using the brain mask plus whichever side-specific nerve masks are
# available; this keeps successful-side AFD valid when the other side fails.
mtnormalise \
    "$WM_FOD_IMAGE" "$FOD_IMAGE" \
    "$GM_FOD_IMAGE" "$DMRI_DIR/nomask_gm_norm.mif" \
    "$CSF_FOD_IMAGE" "$DMRI_DIR/nomask_csf_norm.mif" \
    -mask "$NORMALIZATION_MASK" \
    -check_factors "$DMRI_DIR/nomask_check_factors.txt" \
    -check_norm "$DMRI_DIR/nomask_check_norm.mif" \
    -check_mask "$DMRI_DIR/nomask_check_mask.mif"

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

# Calculate FA and RD for each available side; total always uses the union of
# the successful side masks. A failed side is explicitly represented as NA.
right_fa_mean=NA
right_rd_mean=NA
right_afd_mean=NA
if [[ -f "$RIGHT_TRACK_MASK" ]]; then
    tensor2metric \
      -mask "$RIGHT_TRACK_MASK" \
      -fa right_fa.mif \
      -rd right_rd.mif \
      ../regrid_tensor.mif
fi

left_fa_mean=NA
left_rd_mean=NA
left_afd_mean=NA
if [[ -f "$LEFT_TRACK_MASK" ]]; then
    tensor2metric \
      -mask "$LEFT_TRACK_MASK" \
      -fa left_fa.mif \
      -rd left_rd.mif \
      ../regrid_tensor.mif
fi

tensor2metric \
  -mask optic_tracks_mask.mif \
  -fa total_fa.mif \
  -rd total_rd.mif \
  ../regrid_tensor.mif

# fod2fixel calculates apparent fibre density per fixel; sum those fixel
# values into voxels for each available side and the total mask.
fixel_dirs=(total_optic_fixel)
if [[ -f "$RIGHT_TRACK_MASK" ]]; then
    fod2fixel \
      -mask "$RIGHT_TRACK_MASK" \
      -afd afd.mif \
      ../regrid_nomask_wmfod_norm.mif \
      right_optic_fixel
    fixel2voxel right_optic_fixel/afd.mif sum right_afd.mif
    fixel_dirs+=(right_optic_fixel)
fi

if [[ -f "$LEFT_TRACK_MASK" ]]; then
    fod2fixel \
      -mask "$LEFT_TRACK_MASK" \
      -afd afd.mif \
      ../regrid_nomask_wmfod_norm.mif \
      left_optic_fixel
    fixel2voxel left_optic_fixel/afd.mif sum left_afd.mif
    fixel_dirs+=(left_optic_fixel)
fi

fod2fixel \
  -mask optic_tracks_mask.mif \
  -afd afd.mif \
  ../regrid_nomask_wmfod_norm.mif \
  total_optic_fixel
fixel2voxel total_optic_fixel/afd.mif sum total_afd.mif

# The fixel directories are intermediate products; retain the derived voxel
# maps and remove only those known temporary directories.
rm -r -- "${fixel_dirs[@]}"

# Extract non-zero means so background voxels do not contribute to the CSV.
mean_nonzero() {
    mrstats "$1" -output mean -ignorezero | tr -d '[:space:]'
}

total_fa_mean=$(mean_nonzero total_fa.mif)
total_rd_mean=$(mean_nonzero total_rd.mif)
total_afd_mean=$(mean_nonzero total_afd.mif)
if [[ -f "$RIGHT_TRACK_MASK" ]]; then
    right_fa_mean=$(mean_nonzero right_fa.mif)
    right_rd_mean=$(mean_nonzero right_rd.mif)
    right_afd_mean=$(mean_nonzero right_afd.mif)
fi
if [[ -f "$LEFT_TRACK_MASK" ]]; then
    left_fa_mean=$(mean_nonzero left_fa.mif)
    left_rd_mean=$(mean_nonzero left_rd.mif)
    left_afd_mean=$(mean_nonzero left_afd.mif)
fi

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
