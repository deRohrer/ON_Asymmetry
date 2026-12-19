#!/usr/bin/env bash
set -Eeuo pipefail

# Resolve subject-specific paths passed by the public pipeline entry point.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if [[ "${1:-}" == "--segment-side" ]]; then

    [[ $# == 2 && "$1" == "--segment-side" && "$2" =~ ^(left|right)$ ]] \
        || { printf 'Usage: %s --segment-side left|right\n' "$0" >&2; exit 2; }

    : "${T1_IMAGE:?Missing shared segmentation environment}"
    : "${WORK_T1:?Missing shared segmentation environment}"
    : "${MM_TO_VOX:?Missing shared segmentation environment}"
    : "${ROI_RADIUS_VOX:?Missing shared segmentation environment}"
    : "${WINDOW_VOX:?Missing shared segmentation environment}"
    : "${ERODE_VOX:?Missing shared segmentation environment}"
    : "${cx:?Missing shared segmentation environment}"
    : "${cy:?Missing shared segmentation environment}"
    : "${cz:?Missing shared segmentation environment}"
    : "${cx_vox:?Missing shared segmentation environment}"
    : "${cy_vox:?Missing shared segmentation environment}"
    : "${cz_vox:?Missing shared segmentation environment}"
    : "${LRx:?Missing shared segmentation environment}"
    : "${LRz:?Missing shared segmentation environment}"

    side="$2"
    shell="${side}_shell.mif"
    log() { echo "[$(date '+%F %T')] $*"; }
    fail() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

    # Determine the eye centroid and estimate its radius from shell voxels.
    read ex ey ez <<< "$(mrcentroid "$shell")"
    read ex_vox ey_vox ez_vox <<< "$(mrcentroid "$shell" -voxelspace)"
    maskdump "$shell" | awk -v ex="$ex_vox" -v ey="$ey_vox" -v ez="$ez_vox" '
    {
        dx=$1-ex; dy=$2-ey; dz=$3-ez
        print sqrt(dx*dx + dy*dy + dz*dz)
    }' | sort -n > "${side}_radii.txt"
    R=$(awk '{ val[NR] = $1 } END { print val[int((NR+1)/2)] }' "${side}_radii.txt")

    # Estimate the posterior shell boundary relative to the chiasm.
    dCE=$(awk -v cx="$cx_vox" -v cy="$cy_vox" -v cz="$cz_vox" \
               -v ex="$ex_vox" -v ey="$ey_vox" -v ez="$ez_vox" \
               'BEGIN { print sqrt((cx-ex)^2+(cy-ey)^2+(cz-ez)^2) }')
    threshold=$(awk -v d="$dCE" -v r="$R" -v scale="$MM_TO_VOX" 'BEGIN { print (d - 0.5*r) / scale }')
    log "${side}: R=${R}, dCE=${dCE}, threshold=${threshold}"
    mrtransform "$T1_IMAGE" -template "$WORK_T1" - | \
        mrcalc "$shell" dist_chiasm.mif "$threshold" -le -and 1 -eq - 0 -if \
            "${side}_posterior_shell.mif"

    # Rotate the posterior shell into a local eye-centred frame and locate the
    # minimum-intensity point used as the optic-nerve seed.
    log "${side}: starting rotation and flattening"
    MAT_FWD="${side}_fwd.txt"
    REF_GRID="ref_grid_${side}_shell_space.mif"
    mrinfo "${side}_posterior_shell.mif" -transform | \
    awk -v cx="$cx" -v cy="$cy" -v cz="$cz" \
        -v ex="$ex" -v ey="$ey" -v ez="$ez" \
        -v lrx="$LRx" -v lrz="$LRz" '
        function magnitude(value) {
            return value < 0 ? -value : value
        }

        function fallback_x(projection) {
            if (magnitude(yx) <= magnitude(yy) && magnitude(yx) <= magnitude(yz)) {
                xx = 1; xy = 0; xz = 0
            } else if (magnitude(yy) <= magnitude(yz)) {
                xx = 0; xy = 1; xz = 0
            } else {
                xx = 0; xy = 0; xz = 1
            }
            projection = xx*yx + xy*yy + xz*yz
            xx -= projection*yx
            xy -= projection*yy
            xz -= projection*yz
        }

        BEGIN {
            dx = ex - cx; dy = ey - cy; dz = ez - cz
            len = sqrt(dx*dx + dy*dy + dz*dz)
            if (len == 0) { print "Error: Zero length vector" > "/dev/stderr"; exit 1 }
            yx = dx/len; yy = dy/len; yz = dz/len

            xz = lrz
            if (magnitude(yy) > 1e-12) {
                xy = -(lrx*yx + lrz*yz) / yy
                xx = lrx
            } else if (magnitude(yx) > 1e-12) {
                xy = 1
                xx = -(xy*yy + lrz*yz) / yx
            } else {
                fallback_x()
            }
            xlen = sqrt(xx*xx + xy*xy + xz*xz)
            if (xlen <= 1e-12) {
                fallback_x()
                xlen = sqrt(xx*xx + xy*xy + xz*xz)
            }
            xx/=xlen; xy/=xlen; xz/=xlen
            if (xx < 0) { xx = -xx; xy = -xy; xz = -xz }

            zx = xy*yz - xz*yy
            zy = xz*yx - xx*yz
            zz = xx*yy - xy*yx
        }

        {
            if (NR==1) printf "%.6f %.6f %.6f %.6f\n", xx, xy, xz, -$4
            if (NR==2) printf "%.6f %.6f %.6f %.6f\n", yx, yy, yz, -$4
            if (NR==3) printf "%.6f %.6f %.6f %.6f\n", zx, zy, zz, -$4
        }
    ' > "$MAT_FWD"

    mrtransform "${side}_posterior_shell.mif" -identity "$REF_GRID" -force
    mrtransform "${side}_posterior_shell.mif" -linear "$MAT_FWD" -inverse - | \
        mrtransform - -template "$REF_GRID" -interp nearest "${side}_posterior_shell_trans.mif"
    mrmath "${side}_posterior_shell_trans.mif" mean "${side}_mean.mif" -axis 1

    # Smooth the flattened map with a neighbourhood mean.
    FILTER_DIR="${side}_tmp_filt"
    mkdir -p "$FILTER_DIR"
    WINDOW_SHIFT=$(awk -v window="$WINDOW_VOX" 'BEGIN{printf "%.f", (window - 1 ) / 2  }')
    for i in $(seq "-$WINDOW_SHIFT" "$WINDOW_SHIFT"); do
        for j in $(seq "-$WINDOW_SHIFT" "$WINDOW_SHIFT"); do
            printf '1.000000    0.000000    0.000000    %s\n0.000000    1.000000    0.000000    0.000000\n0.000000    0.000000    1.000000    %s\n' \
                "$i" "$j" > "$FILTER_DIR/shift_transform.txt"
            mrtransform "${side}_mean.mif" -linear "$FILTER_DIR/shift_transform.txt" - | \
                mrtransform "${side}_mean.mif" -template - "$FILTER_DIR/s_${i}_${j}.mif"
        done
    done
    mrcat "$FILTER_DIR"/s_*.mif "${FILTER_DIR}/stack.mif" -axis 1 -quiet
    mrmath "${FILTER_DIR}/stack.mif" mean "${side}_mean_filtered.mif" -axis 1
    rm -rf -- "$FILTER_DIR"

    # Erode the padded map while preserving its original dimensions.
    PAD_IMAGE="pad_${side}.mif"
    ERODE_IMAGE="erode_${side}.mif"
    EMPTY_IMAGE="empty_${side}.mif"
    COL_IMAGE="col_${side}.mif"
    mrgrid "${side}_mean_filtered.mif" pad -uniform "$ERODE_VOX" "$PAD_IMAGE" -force
    mredit "$PAD_IMAGE" \
        -plane 1 "$(seq -s ',' 0 "$((ERODE_VOX - 1))")" 1 \
        -plane 1 "$(seq -s ',' "$((ERODE_VOX + 1))" "$((2 * ERODE_VOX))")" 1 - | \
        maskfilter - erode -npass "$ERODE_VOX" - | \
        mrgrid - crop -uniform "$ERODE_VOX" - | \
        mrcalc - 1 "${side}_mean_filtered.mif" -replace "$ERODE_IMAGE" -force

    # Locate the minimum non-zero point within the shell's occupied column.
    read px py pz <<< "$(mrthreshold "$ERODE_IMAGE" -bottom 1 -ignorezero - | \
        mrcalc "$ERODE_IMAGE" - -and - | maskdump -)"
    DIM_Y=$(mrinfo "${side}_posterior_shell_trans.mif" -size | awk '{print $2}')
    mrcalc "${side}_posterior_shell_trans.mif" 0 -multiply "$EMPTY_IMAGE" -force
    mredit "$EMPTY_IMAGE" \
        $(for i in $(seq 1 "$DIM_Y"); do echo "-voxel $px,$i,$pz 1 "; done) \
        "$COL_IMAGE" -force
    read px py pz <<< "$(mrcalc "${side}_posterior_shell_trans.mif" "$COL_IMAGE" -and - | \
        maskdump - | tail -n 1)"

    # Map the seed back through the inverse rotation and source-image transform.
    MAT_INV="${side}_inv.txt"
    TMP_MAT="tmp_${side}_mat.txt"
    ORIG_TRANSFORM="orig_${side}_transform.txt"
    ORIG_MAT="orig_${side}_mat.txt"
    transformcalc "$MAT_FWD" invert "$TMP_MAT" -force
    tail -n 4 "$TMP_MAT" > "$MAT_INV"
    mrinfo "${side}_posterior_shell.mif" -transform > "$TMP_MAT"
    transformcalc "$TMP_MAT" invert "$ORIG_TRANSFORM" -force
    tail -n 4 "$ORIG_TRANSFORM" > "$ORIG_MAT"
    rm -- "$TMP_MAT" "$ORIG_TRANSFORM"

    echo "$px $py $pz" | awk -v mat_inv="$MAT_INV" -v mat_vox="$ORIG_MAT" '
        function read_matrix(file, m,   row, line, a, n) {
            row=0
            while ((getline line < file) > 0) {
                n = split(line, a)
                if (n >= 4) {
                    row++
                    m[row,1]=a[1]; m[row,2]=a[2]; m[row,3]=a[3]; m[row,4]=a[4]
                }
            }
            close(file)
        }

        function apply(m, x, y, z,   nx, ny, nz) {
            nx = m[1,1]*x + m[1,2]*y + m[1,3]*z + m[1,4]
            ny = m[2,1]*x + m[2,2]*y + m[2,3]*z + m[2,4]
            nz = m[3,1]*x + m[3,2]*y + m[3,3]*z + m[3,4]
            return nx " " ny " " nz
        }

        BEGIN {
            read_matrix(mat_inv, M1)
            read_matrix(mat_vox, M2)
        }

        {
            res1 = apply(M1, $1, $2, $3)
            split(res1, p1, " ")
            res2 = apply(M2, p1[1], p1[2], p1[3])
            split(res2, p2, " ")
            printf "%.0f %.0f %.0f\n", p2[1], p2[2], p2[3]
        }
    ' > "${side}_optic_seed_voxel.txt"

    rm -- "$MAT_FWD" "$MAT_INV" "$ORIG_MAT" "$REF_GRID"
    [[ -s "${side}_optic_seed_voxel.txt" ]] \
        || fail "Missing optic nerve seed coordinate for $side"
    read sx sy sz < "${side}_optic_seed_voxel.txt"

    # Rasterize spheres around the seed and intersect them with the shell.
    sphere_edit_args=()
    for radius in $(seq "$ROI_RADIUS_VOX"); do
        sphere_edit_args+=(-sphere "$sx,$sy,$sz" "$radius" 1)
    done
    mrcalc outer_shell.mif 1 0 -replace - | \
        mredit "${sphere_edit_args[@]}" - "${side}_sphere_mask.mif"
    mrcalc outer_shell.mif "${side}_sphere_mask.mif" -and "${side}_optic_nerve_ROI.mif"

    roi_voxels=$(mrstats "${side}_optic_nerve_ROI.mif" -ignorezero -output count | tr -d '[:space:]')
    [[ "$roi_voxels" =~ ^[0-9]+$ ]] && ((roi_voxels > 0)) \
        || fail "No voxels in ${side}_optic_nerve_ROI.mif"

    log "${side}: optic-nerve ROI created with ${roi_voxels} voxels"
    exit 0
fi

: "${ON_SUBJECT_DIR:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_SUBJECT_ID:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_AEYE_INPUT_DIR:?Run this stage via optic_nerve_pipeline.sh}"
: "${ON_AEYE_OUTPUT_DIR:?Run this stage via optic_nerve_pipeline.sh}"

SUBJECT_ID="$ON_SUBJECT_ID"
DMRI_DIR="$ON_SUBJECT_DIR/dMRI"
SUBJECT_OUT="$DMRI_DIR/Optic_Nerve"
T1_IMAGE="$DMRI_DIR/T1.nii"
AEYE_INPUT_DIR="$ON_AEYE_INPUT_DIR"
AEYE_OUTPUT_DIR="$ON_AEYE_OUTPUT_DIR"

mkdir -p -- "$SUBJECT_OUT" "$AEYE_INPUT_DIR" "$AEYE_OUTPUT_DIR"
cd -- "$SUBJECT_OUT"

log() { echo "[$(date '+%F %T')] $*"; }
die() { echo "[ERROR] $*" >&2; exit 1; }

[[ -f "$T1_IMAGE" ]] || die "Missing T1 image: $T1_IMAGE"
for tool in mrinfo mrgrid mrconvert mrtransform mrcalc maskfilter mrcentroid \
    mrstats warpinit maskdump mrcat mrmath mredit mrthreshold transformcalc; do
    command -v "$tool" >/dev/null 2>&1 || die "Required MRtrix command not found: $tool"
done
log "Starting segmentation for ${SUBJECT_ID}"

# Segmentation geometry parameters. Distances are specified in millimetres and
# converted to voxels after the working T1 grid has been selected.
ISO_TOL=0.05
SPHERE_RADIUS_MM=2
SHELL_INNER_MM=2
SHELL_OUTER_MM=5

# Segmentation labels used to derive the eye-fluid, chiasm, and cortical masks.
LABEL_EYE_LIQUID=259
LABEL_CHIASM=85
LABEL_RIGHT_CORTEX=3
LABEL_LEFT_CORTEX=42

# Reject implausibly unbalanced left/right candidate shells before continuing.
MAX_LR_IMBALANCE_RATIO=5

WINDOW_MM=3
ERODE_MM=6
ERODE_CORTEX_MM=1

read vx vy vz <<< "$(mrinfo "${T1_IMAGE}" -spacing)"

abs() { awk -v v="$1" 'BEGIN{print (v<0)?-v:v}'; }

dxy=$(abs "$(awk -v a="$vx" -v b="$vy" 'BEGIN{print a-b}')")
dxz=$(abs "$(awk -v a="$vx" -v b="$vz" 'BEGIN{print a-b}')")
dyz=$(abs "$(awk -v a="$vy" -v b="$vz" 'BEGIN{print a-b}')")

min_vox=$(awk -v vx="$vx" -v vy="$vy" -v vz="$vz" 'BEGIN{
    min = vx
    if (vy < min) min = vy
    if (vz < min) min = vz
    print min
}')

# Regrid anisotropic T1s to the smallest voxel spacing before building masks.
if  awk -v dxy="$dxy" -v dxz="$dxz" -v dyz="$dyz" -v tol="$ISO_TOL" \
    'BEGIN{exit( (dxy<tol && dxz<tol && dyz<tol )?1:0 )}'; then
    log "Voxel anisotropy too high: Regridding..."
    mrgrid "${T1_IMAGE}" regrid -voxel "$min_vox" "regrid_$(basename $T1_IMAGE)"
    T1_IMAGE="regrid_$(basename $T1_IMAGE)"
    read vx vy vz <<< "$(mrinfo "${T1_IMAGE}" -spacing)"
fi

voxel_size=$(awk -v a="$vx" -v b="$vy" -v c="$vz" \
    'BEGIN{printf "%.6f",(a+b+c)/3}')

WORK_T1="T1_working.mif"
MM_TO_VOX=1.0

# Use a 1 mm working grid when the source is coarser; for finer isotropic
# images, retain their grid and scale millimetre-based distances accordingly.
if awk -v v="$voxel_size" -v tol="$ISO_TOL" \
   'BEGIN{exit( ((v-1)<tol && (1-v)<tol)?0:1 )}'; then

    mrconvert "${T1_IMAGE}" "${WORK_T1}"
    MM_TO_VOX=1.0

elif awk -v v="$voxel_size" 'BEGIN{exit(v>1?0:1)}'; then

    mrgrid "${T1_IMAGE}" regrid -voxel 1 "${WORK_T1}"
    voxel_size=1.0
    MM_TO_VOX=1.0

else

    mrconvert "${T1_IMAGE}" "${WORK_T1}"
    MM_TO_VOX=$(awk -v v="$voxel_size" 'BEGIN{printf "%.6f",1/v}')

fi

mm_to_vox() {
    awk -v mm="$1" -v scale="$MM_TO_VOX" \
        'BEGIN{printf "%d",(mm*scale)}'
}

# Convert the anatomical distance settings to voxel counts on the working grid.
SHELL_OUTER_VOX=$(mm_to_vox "${SHELL_OUTER_MM}")
SHELL_INNER_VOX=$(mm_to_vox "${SHELL_INNER_MM}")
ROI_RADIUS_VOX=$(mm_to_vox "${SPHERE_RADIUS_MM}")
WINDOW_VOX=$(mm_to_vox "${WINDOW_MM}")
ERODE_VOX=$(mm_to_vox "${ERODE_MM}")
ERODE_CORTEX_VOX=$(mm_to_vox "${ERODE_CORTEX_MM}")

# Generate or reuse the SAMSEG segmentation, then resample labels onto the
# working T1 grid with nearest-neighbour interpolation.

SAMSEG_OUT="${SUBJECT_OUT}/samsegOutput"
SEG_FILE="${SAMSEG_OUT}/seg.mgz"

if [[ ! -f "${SEG_FILE}" ]]; then
    command -v run_samseg >/dev/null 2>&1 \
        || die "FreeSurfer SAMSEG (run_samseg) is required when ${SEG_FILE} is not already available; install FreeSurfer, source SetUpFreeSurfer.sh, and configure its license"
    run_samseg --input "${T1_IMAGE}" --output "${SAMSEG_OUT}"
fi

[[ -f "${SEG_FILE}" ]] || die "SAMSEG failed"
mrconvert "${SEG_FILE}" - | \
mrtransform - -template "${WORK_T1}" -interp nearest seg.mif

# Separate the two connected eye-liquid components and dilate the chiasm
# label to create the anatomical reference used in later steps.

mrcalc seg.mif ${LABEL_EYE_LIQUID} -eq 1 0 -if eye_liquid_raw.mif
maskfilter eye_liquid_raw.mif connect -largest bigger_eye.mif
mrcalc bigger_eye.mif eye_liquid_raw.mif -xor - | \
    maskfilter - connect -largest smaller_eye.mif
mrcalc bigger_eye.mif smaller_eye.mif -or eye_liquid_mask.mif

mrcalc seg.mif ${LABEL_CHIASM} -eq 1 0 -if chiasm_mask.mif
maskfilter chiasm_mask.mif dilate -npass 1 filled_chiasm_mask.mif

# The difference between the two dilated eye masks forms a shell around the
# eye-liquid labels.
maskfilter eye_liquid_mask.mif dilate -npass "${SHELL_INNER_VOX}" inner_mask.mif
maskfilter eye_liquid_mask.mif dilate -npass "${SHELL_OUTER_VOX}" outer_mask.mif
mrcalc outer_mask.mif inner_mask.mif -neq outer_shell.mif -datatype bit

# Split the shell into connected components, then assign anatomical left and
# right by comparing their scanner-space centroids.

maskfilter outer_shell.mif connect -largest right_shell.mif
mrcalc right_shell.mif outer_shell.mif -xor - | \
    maskfilter - connect -largest left_shell.mif

read lx ly lz <<< $(mrcentroid left_shell.mif)
read rx ry rz <<< $(mrcentroid right_shell.mif)

# Correct the component labels if scanner x indicates they were assigned
# opposite to anatomical left/right.
do_swap=$(awk -v rx="$rx" -v lx="$lx" 'BEGIN { print (rx < lx ? 1 : 0) }')

if [[ "$do_swap" -eq 1 ]]; then
    echo "Swapping shells: Right seems to be on the Left."
    mv left_shell.mif tmp.mif
    mv right_shell.mif left_shell.mif
    mv tmp.mif right_shell.mif
fi

read lx ly lz <<< $(mrcentroid left_shell.mif)
read rx ry rz <<< $(mrcentroid right_shell.mif)

lv=$(mrstats left_shell.mif -output count)
rv=$(mrstats right_shell.mif -output count)

ratio_lr=$(awk -v l="$lv" -v r="$rv" 'BEGIN{print (l>r?l/r:r/l)}')
awk -v r="${ratio_lr}" -v t="${MAX_LR_IMBALANCE_RATIO}" \
  'BEGIN{exit(r<=t?0:1)}' \
  || die "Left/right shell imbalance too large (ratio=${ratio_lr})"

# Use the chiasm centroid for both posterior cropping and the local-frame
# rotations below.
read cx cy cz <<< $(mrcentroid filled_chiasm_mask.mif)
read cx_vox cy_vox cz_vox <<< $(mrcentroid filled_chiasm_mask.mif -voxelspace)


warpinit seg.mif warp-'[]'.mif

# Build a scanner-space distance map from each voxel to the chiasm centroid.
mrcalc warp-0.mif "${cx}" -sub 2 -pow \
    warp-1.mif "${cy}" -sub 2 -pow -add \
    warp-2.mif "${cz}" -sub 2 -pow -add \
    -sqrt dist_chiasm.mif

read LRx LRy LRz  <<< $(awk -v lx="$lx" -v ly="$ly" -v lz="$lz" \
                -v rx="$rx" -v ry="$ry" -v rz="$rz" \
                'BEGIN { printf "%.6f %.6f %.6f", rx-lx, ry-ly, rz-lz } ')

export T1_IMAGE WORK_T1 MM_TO_VOX ROI_RADIUS_VOX WINDOW_VOX ERODE_VOX
export cx cy cz cx_vox cy_vox cz_vox LRx LRz

successful_roi_sides=()
for side in left right; do
    if bash "$SCRIPT_DIR/optic_nerve_segmentation.sh" --segment-side "$side"; then
        successful_roi_sides+=("$side")
    else
        printf 'Skipping %s-side ROI generation; the other side will still be processed.\n' "$side" >&2
    fi
done
((${#successful_roi_sides[@]} > 0)) \
    || die "Neither optic nerve produced a usable ROI"

log "Created ROIs for ${successful_roi_sides[*]}; continuing with shared exclusion masks"

# Build a shared exclusion mask for the posterior half and cortical regions,
# and create the two masked T1 images consumed by the external Aeye model.

read ecx ecy ecz <<< $(awk -v lx="$lx" -v ly="$ly" -v lz="$lz" \
                -v dex="$LRx" -v dey="$LRy" -v dez="$LRz" \
                'BEGIN { printf "%.6f %.6f %.6f", lx + dex/2, ly + dey/2, lz + dez/2 } ')

MAT_FWD_EXCLUDE="exclude_fwd.txt"

# Build a local frame aimed from the chiasm toward the midpoint between the
# eyes; use its axes to define the posterior-half exclusion plane.
mrinfo "filled_chiasm_mask.mif" -transform | \
awk -v cx="$cx" -v cy="$cy" -v cz="$cz" \
    -v ecx="$ecx" -v ecy="$ecy" -v ecz="$ecz" \
    -v lrx="$LRx" -v lrz="$LRz" '
    function magnitude(value) {
        return value < 0 ? -value : value
    }

    function fallback_x(projection) {
        # Choose the coordinate axis least aligned with Y, then project it
        # perpendicular to Y so the frame remains defined in degenerate cases.
        if (magnitude(yx) <= magnitude(yy) && magnitude(yx) <= magnitude(yz)) {
            xx = 1; xy = 0; xz = 0
        } else if (magnitude(yy) <= magnitude(yz)) {
            xx = 0; xy = 1; xz = 0
        } else {
            xx = 0; xy = 0; xz = 1
        }
        projection = xx*yx + xy*yy + xz*yz
        xx -= projection*yx
        xy -= projection*yy
        xz -= projection*yz
    }

    BEGIN {
        # Point the local Y axis from the chiasm toward the eye midpoint.
        dx = ecx - cx; dy = ecy - cy; dz = ecz - cz
        len = sqrt(dx*dx + dy*dy + dz*dz)
        if (len == 0) { print "Error: Zero length vector" > "/dev/stderr"; exit 1 }

        # Normalize the chiasm-to-midpoint vector.
        yx = dx/len; yy = dy/len; yz = dz/len

        # Construct a perpendicular axis aligned to left/right. Fall back to
        # a stable coordinate axis when the reference is degenerate.
        xz = lrz
        if (magnitude(yy) > 1e-12) {
            xy = -(lrx*yx + lrz*yz) / yy
            xx = lrx
        } else if (magnitude(yx) > 1e-12) {
            xy = 1
            xx = -(xy*yy + lrz*yz) / yx
        } else {
            fallback_x()
        }
        xlen = sqrt(xx*xx + xy*xy + xz*xz)
        if (xlen <= 1e-12) {
            fallback_x()
            xlen = sqrt(xx*xx + xy*xy + xz*xz)
        }
        xx/=xlen; xy/=xlen; xz/=xlen
        if (xx < 0) { xx = -xx; xy = -xy; xz = -xz }

        # Complete the local basis with the cross product.
        zx = xy*yz - xz*yy
        zy = xz*yx - xx*yz
        zz = xx*yy - xy*yx
    }

    # Preserve the source-grid translation while replacing its orientation.
    {
        if (NR==1) printf "%.6f %.6f %.6f %.6f\n", xx, xy, xz, -$4
        if (NR==2) printf "%.6f %.6f %.6f %.6f\n", yx, yy, yz, -$4
        if (NR==3) printf "%.6f %.6f %.6f %.6f\n", zx, zy, zz, -$4
    }
' > "$MAT_FWD_EXCLUDE"

# Transform the chiasm grid into a frame whose Y axis follows the anterior /
# posterior direction used to define the excluded brain half.
mrtransform filled_chiasm_mask.mif -identity exclusion_ref_grid.mif

mrtransform filled_chiasm_mask.mif -linear "$MAT_FWD_EXCLUDE" -inverse - | \
mrtransform - -template exclusion_ref_grid.mif -interp nearest chiasm_mask_exclude.mif

# Mark one half of the rotated grid, then transform that binary mask back into
# the working T1 space.
read cx_exclude cy_exclude cz_exclude <<< $(mrcentroid chiasm_mask_exclude.mif)

mrcalc chiasm_mask_exclude.mif 0 -multiply empty_exclude.mif

mredit -plane 1 $(seq -s, 0 $cy_exclude) 1 empty_exclude.mif exclusion_mask_trans.mif

# Invert the transform to map the exclusion mask back to the working T1 space.
mrtransform exclusion_mask_trans.mif -linear "$MAT_FWD_EXCLUDE" - | \
mrtransform - -template filled_chiasm_mask.mif -interp nearest half_exclusion_mask.mif -datatype bit

# Combine the non-cortical posterior exclusion with eroded cortex labels.
mrcalc seg.mif "${LABEL_RIGHT_CORTEX}" -eq \
    seg.mif "${LABEL_LEFT_CORTEX}" -eq -or 1 0 -if cortex_mask.mif -datatype bit
maskfilter cortex_mask.mif erode -npass "${ERODE_CORTEX_VOX}" - | mrcalc - half_exclusion_mask.mif -or exclusion_mask.mif -datatype bit

# Create the left-half crop and its complement, then write Aeye inputs only for
# sides whose optic-nerve ROI was successfully generated.
mredit -plane 0 $(seq -s, 0 $cx_exclude) 1 empty_exclude.mif left_half_trans.mif
mrtransform left_half_trans.mif -linear "$MAT_FWD_EXCLUDE" - | \
mrtransform - -template filled_chiasm_mask.mif -interp nearest left_half.mif -datatype bit

created_aeye_sides=()
for side in "${successful_roi_sides[@]}"; do
    if [[ "$side" == left ]]; then
        if mrcalc left_half.mif 1 "$WORK_T1" -replace \
            "$AEYE_INPUT_DIR/left_${SUBJECT_ID}_0000.nii.gz"; then
            created_aeye_sides+=(left)
        else
            rm -f -- "$AEYE_INPUT_DIR/left_${SUBJECT_ID}_0000.nii.gz"
            printf 'Error: Could not create left Aeye input; right-side processing can continue\n' >&2
        fi
    else
        if mrcalc left_half.mif 0 "$WORK_T1" -replace \
            "$AEYE_INPUT_DIR/right_${SUBJECT_ID}_0000.nii.gz"; then
            created_aeye_sides+=(right)
        else
            rm -f -- "$AEYE_INPUT_DIR/right_${SUBJECT_ID}_0000.nii.gz"
            printf 'Error: Could not create right Aeye input; left-side processing can continue\n' >&2
        fi
    fi
done
((${#created_aeye_sides[@]} > 0)) \
    || die "No Aeye input image could be created"

log "Created shared exclusion mask and Aeye inputs for ${created_aeye_sides[*]}"