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
    "$SUBJECT_OUT/right_optic_nerve_ROI.mif" \
    "$SUBJECT_OUT/left_optic_nerve_ROI.mif" \
    "$SUBJECT_OUT/filled_chiasm_mask.mif" \
    "$SUBJECT_OUT/inner_mask.mif" \
    "$SUBJECT_OUT/exclusion_mask.mif" \
    "$AEYE_OUTPUT_DIR/right_${SUBJECT_ID}_excl.mif" \
    "$AEYE_OUTPUT_DIR/left_${SUBJECT_ID}_excl.mif"; do
    [[ -f "$input" ]] || { printf 'Error: Missing tracking input: %s\n' "$input" >&2; exit 1; }
done
for tool in tckgen tckinfo tckmap mrcalc mrmath mrstats; do
    command -v "$tool" >/dev/null 2>&1 \
        || { printf 'Error: Required MRtrix command not found: %s\n' "$tool" >&2; exit 1; }
done

cd -- "$SUBJECT_OUT"

require_nonempty_tractogram() {
    local tractogram="$1"
    local count
    count="$(tckinfo -quiet -count "$tractogram" \
        | awk '/actual count in file:/ { print $NF }')"
    if [[ ! "$count" =~ ^[0-9]+$ ]] || ((count == 0)); then
        printf 'Error: No streamlines were accepted for %s (seed-attempt cap: %s)\n' \
            "$tractogram" "$MAX_SEEDS" >&2
        exit 1
    fi
}

require_nonempty_mask() {
    local mask="$1"
    local count
    count="$(mrstats "$mask" -ignorezero -output count | tr -d '[:space:]')"
    if [[ ! "$count" =~ ^[0-9]+$ ]] || ((count == 0)); then
        printf 'Error: No voxels remain in streamline mask %s after thresholding\n' \
            "$mask" >&2
        exit 1
    fi
}

# Each side is tracked in both directions. -select is the accepted-streamline
# target; -seeds independently caps attempts per invocation. The default cap is
# 7,500,000,000; an explicit value of 0 means unlimited.

# Seed on the orbital ROI and require passage through the chiasm.
tckgen "$FOD_IMAGE" \
    -algorithm ifod2 \
    -seed_unidirectional \
    -seed_image right_optic_nerve_ROI.mif \
    -include filled_chiasm_mask.mif \
    -exclude inner_mask.mif \
    -select "${MAX_STREAMLINES}" "right_optic_tracks_${MAX_STREAMLINES}.tck" \
    -seeds "${MAX_SEEDS}" -stop -cutoff 0.01 -minlength 15 -maxlength 120 \
    -exclude exclusion_mask.mif \
    -exclude "$AEYE_OUTPUT_DIR/right_${SUBJECT_ID}_excl.mif"
require_nonempty_tractogram "right_optic_tracks_${MAX_STREAMLINES}.tck"

# Reverse the seed/waypoint roles to track from the chiasm toward the orbit.
tckgen "$FOD_IMAGE" \
    -algorithm ifod2 \
    -seed_unidirectional \
    -seed_image filled_chiasm_mask.mif \
    -include right_optic_nerve_ROI.mif \
    -exclude inner_mask.mif \
    -select "${MAX_STREAMLINES}" "right_optic_tracks_${MAX_STREAMLINES}_reverse.tck" \
    -seeds "${MAX_SEEDS}" -stop -cutoff 0.01 -minlength 15 -maxlength 120 \
    -exclude exclusion_mask.mif \
    -exclude "$AEYE_OUTPUT_DIR/right_${SUBJECT_ID}_excl.mif"
require_nonempty_tractogram "right_optic_tracks_${MAX_STREAMLINES}_reverse.tck"

# Map each direction, average the maps, then remove voxels below the rounded-up
# integer threshold of 1% of the requested streamline target.
tckmap right_optic_tracks_${MAX_STREAMLINES}.tck -template "$T1_IMAGE" right_optic_tracks_${MAX_STREAMLINES}.mif
tckmap right_optic_tracks_${MAX_STREAMLINES}_reverse.tck -template "$T1_IMAGE" right_optic_tracks_${MAX_STREAMLINES}_reverse.mif

mrmath right_optic_tracks_${MAX_STREAMLINES}.mif right_optic_tracks_${MAX_STREAMLINES}_reverse.mif mean - | \
    mrcalc - "$STREAMLINE_THRESHOLD" -lt 0 - -if mean_filter_right_optic_tracks_${MAX_STREAMLINES}.mif
require_nonempty_mask "mean_filter_right_optic_tracks_${MAX_STREAMLINES}.mif"

# Repeat the same bidirectional tracking procedure for the left optic nerve.
tckgen "$FOD_IMAGE" \
    -algorithm ifod2 \
    -seed_unidirectional \
    -seed_image left_optic_nerve_ROI.mif \
    -include filled_chiasm_mask.mif \
    -exclude inner_mask.mif \
    -select "${MAX_STREAMLINES}" "left_optic_tracks_${MAX_STREAMLINES}.tck" \
    -seeds "${MAX_SEEDS}" -stop -cutoff 0.01 -minlength 15 -maxlength 120 \
    -exclude exclusion_mask.mif \
    -exclude "$AEYE_OUTPUT_DIR/left_${SUBJECT_ID}_excl.mif"
require_nonempty_tractogram "left_optic_tracks_${MAX_STREAMLINES}.tck"


tckgen "$FOD_IMAGE" \
    -algorithm ifod2 \
    -seed_unidirectional \
    -seed_image filled_chiasm_mask.mif \
    -include left_optic_nerve_ROI.mif \
    -exclude inner_mask.mif \
    -select "${MAX_STREAMLINES}" "left_optic_tracks_${MAX_STREAMLINES}_reverse.tck" \
    -seeds "${MAX_SEEDS}" -stop -cutoff 0.01 -minlength 15 -maxlength 120 \
    -exclude exclusion_mask.mif \
    -exclude "$AEYE_OUTPUT_DIR/left_${SUBJECT_ID}_excl.mif"
require_nonempty_tractogram "left_optic_tracks_${MAX_STREAMLINES}_reverse.tck"


# Apply the same mean-first threshold to the left optic-nerve maps.
tckmap left_optic_tracks_${MAX_STREAMLINES}.tck -template "$T1_IMAGE" left_optic_tracks_${MAX_STREAMLINES}.mif
tckmap left_optic_tracks_${MAX_STREAMLINES}_reverse.tck -template "$T1_IMAGE" left_optic_tracks_${MAX_STREAMLINES}_reverse.mif

mrmath left_optic_tracks_${MAX_STREAMLINES}.mif left_optic_tracks_${MAX_STREAMLINES}_reverse.mif mean - | \
    mrcalc - "$STREAMLINE_THRESHOLD" -lt 0 - -if mean_filter_left_optic_tracks_${MAX_STREAMLINES}.mif
require_nonempty_mask "mean_filter_left_optic_tracks_${MAX_STREAMLINES}.mif"


# Union the side-specific masks for the total-nerve metric calculation.
mrcalc mean_filter_right_optic_tracks_${MAX_STREAMLINES}.mif mean_filter_left_optic_tracks_${MAX_STREAMLINES}.mif -or optic_tracks_mask.mif -datatype bit


echo '------------------------------------------------------------'
echo 'optic_track finished.'
echo "Date: $(date)"
echo '------------------------------------------------------------'
