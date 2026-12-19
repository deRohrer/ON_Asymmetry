# Optic Nerve Asymmetry Pipeline

Bash workflow for diffusion FOD preparation, optic-nerve segmentation and
tracking, and FA, RD, and AFD metrics. Run the full workflow for a cohort with
`--all`, or run stages individually. This repository does not include the
original SLURM scripts and does not preprocess or coregister raw DWI data.

The pipeline was created for a project to investigate fractional anisotropy (FA), radial diffusivity (RD), and apparent fiber density (AFD) of optic nerves in people with bipolar disorder.

> **NOTE:**
> The input DWI must already be coregistered to `T1.nii`. (See [Structural connectome construction using constrained spherical deconvolution in multi-shell diffusion-weighted magnetic resonance imaging](https://doi.org/10.1038/s41596-024-01129-1) for instructions on this.)

## Contents

- [Workflow](#workflow)
- [Requirements](#requirements)
- [Prepare the data](#prepare-the-data)
- [Run the workflow](#run-the-workflow)
- [Run stages individually](#run-stages-individually)
- [Options](#options)
- [Outputs and reruns](#outputs-and-reruns)
- [License and external software](#license-and-external-software)
- [Validation and AI assistance](#validation-and-ai-assistance)

## Workflow

1. **FOD preparation** estimates tissue response functions and FODs and
   generates a diffusion tensor.
2. **Segmentation** creates optic-nerve ROIs and input images for Aeye. It
   runs FreeSurfer SAMSEG if its segmentation is not already available.
3. **Aeye** produces segmentation predictions used to create tracking
   exclusion masks.
4. **Tracking** generates left/right tractograms and streamline masks.
5. **Metrics** calculates FA, RD, and AFD and writes a per-subject CSV.

`--all` runs these steps for a cohort, including Aeye inference. In single
subject mode, run the stages in order and perform Aeye inference between
segmentation and tracking.

## Requirements

- Bash and [MRtrix3](https://www.mrtrix.org/), available in the active shell.
- FreeSurfer 7.2 or newer with SAMSEG and a configured license, unless the
  subject's SAMSEG segmentation already exists.
- For `--all`: Docker, an NVIDIA driver and NVIDIA Container Toolkit, and the
  Aeye image. Individual stages allow Aeye to be run separately.

The scripts do not install dependencies, activate environments, load cluster
modules, or set a CPU count. Activate MRtrix3 and initialize FreeSurfer in the
shell before running the relevant stages.

Install MRtrix3 with Conda:

```bash
conda create -n optic-nerve -c conda-forge -c MRtrix3 mrtrix3 libstdcxx-ng
conda activate optic-nerve
mrinfo -version
```

For an existing environment, use `conda install` with the same channels and
packages. Initialize FreeSurfer and its license as appropriate for your
installation:

```bash
export FREESURFER_HOME=/path/to/freesurfer
source "$FREESURFER_HOME/SetUpFreeSurfer.sh"
export FS_LICENSE="$HOME/license.txt"
```

See the [MRtrix3 Conda instructions](https://www.mrtrix.org/download/linux-anaconda/),
[FreeSurfer installation guide](https://surfer.nmr.mgh.harvard.edu/fswiki/DownloadAndInstall),
and [SAMSEG documentation](https://surfer.nmr.mgh.harvard.edu/fswiki/Samseg).

## Prepare the data

Use the following layout. For a cohort, put each subject directory directly
under the root directory:

```text
data/
├── sub-001/
│   └── dMRI/
│       ├── T1.nii
│       └── dwi_processed_coregistered.mif
└── sub-002/
    └── dMRI/
        ├── T1.nii
        └── dwi_processed_coregistered.mif
```

`T1.nii` must be the structural image to which the DWI was coregistered. The
DWI must have a valid MRtrix gradient scheme and at least three distinct
b-value shells, including b=0, for three-tissue MSMT-CSD. The FOD stage checks
this requirement. The pipeline does not perform denoising, motion or
distortion correction, bias-field correction, or coregistration.

The input data and generated images should not be committed to this code
repository; `data/` and common neuroimaging file formats are git-ignored.

## Run the workflow

From the repository directory, run the full workflow on a cohort:

```bash
bash optic_nerve_pipeline.sh \
  --all \
  --subject-root /path/to/data \
  --dwi-image dwi_processed_coregistered.mif
```

Subjects are processed sequentially. Missing inputs or subject-level stage
failures are reported and that subject is skipped while the cohort continues;
the command exits nonzero if any subjects were skipped. A failure of the
combined Aeye inference stops the remaining cohort workflow.

The default Aeye image is
[`jaimebarran/fw_gear_aeye:0.0.1`](https://hub.docker.com/r/jaimebarran/fw_gear_aeye).
Docker inference uses all GPUs exposed to the container. See [Aeye's Docker
instructions](https://github.com/jaimebarran/a-eye#-using-the-docker-image)
for details. On clusters without Docker GPU support, run stages individually
and perform the Aeye handoff in an environment supported by the cluster.

## Run stages individually

Set `--subject-dir` to a subject directory and run FOD preparation and
segmentation:

```bash
bash optic_nerve_pipeline.sh \
  --subject-dir data/sub-001 \
  --stage fod \
  --dwi-image dwi_processed_coregistered.mif

bash optic_nerve_pipeline.sh \
  --subject-dir data/sub-001 \
  --stage segmentation
```

Segmentation creates Aeye inputs named
`left_<ID>_0000.nii.gz` and `right_<ID>_0000.nii.gz`. Run Aeye externally,
then place its predictions (`left_<ID>.nii.gz` and `right_<ID>.nii.gz`) in the
subject's `Aeye_output/` directory. Convert the predictions to exclusion masks
with the same label rule used by `--all` (exclude labels 0 and 3):

```bash
for side in left right; do
  mrcalc "data/sub-001/Aeye_output/${side}_sub-001.nii.gz" \
    0 -neq "data/sub-001/Aeye_output/${side}_sub-001.nii.gz" 3 -neq -and \
    "data/sub-001/Aeye_output/${side}_sub-001_excl.mif" -datatype bit
done
```

Then run tracking and metrics:

```bash
bash optic_nerve_pipeline.sh \
  --subject-dir data/sub-001 \
  --stage tracking

bash optic_nerve_pipeline.sh \
  --subject-dir data/sub-001 \
  --stage metrics
```

Use the same `--subject-id` for segmentation, tracking, and metrics if it
differs from the subject directory name. For manual Aeye runs, the input and
output directories can be set with `--aeye-input-dir` and
`--aeye-output-dir`. If `dMRI/Optic_Nerve/samsegOutput/seg.mgz` already exists,
segmentation reuses it without running SAMSEG.

## Options

Run `bash optic_nerve_pipeline.sh --help` for usage. Main options:

| Option                                           | Purpose                                                                                                       |
| ------------------------------------------------ | ------------------------------------------------------------------------------------------------------------- |
| `--all`                                          | Run the full cohort workflow.                                                                                 |
| `--subject-root DIR`                             | Root containing subject directories; used with `--all`.                                                       |
| `--subject-dir DIR`                              | Directory of one subject; used for individual stages.                                                         |
| `--stage STAGE`                                  | One of `fod`, `segmentation`, `tracking`, or `metrics`.                                                       |
| `--dwi-image NAME`                               | DWI filename inside each subject's `dMRI/`; required for FOD and `--all`.                                     |
| `--subject-id ID`                                | Aeye filename label; defaults to the subject directory name.                                                  |
| `--max-streamlines N`                            | Accepted streamline target per side and direction; default `500`. Use the same value for metrics as tracking. |
| `--max-seeds N`                                  | Seed-attempt cap per side and direction; default `7500000000`. `0` means unlimited.                           |
| `--aeye-image IMAGE`                             | Aeye Docker image for `--all`; default `jaimebarran/fw_gear_aeye:0.0.1`.                                      |
| `--aeye-input-dir DIR` / `--aeye-output-dir DIR` | Override the Aeye handoff directories.                                                                        |

`--max-streamlines` and `--max-seeds` apply independently. The seed cap is not
a time limit. If reached before the accepted-streamline target, a direction
may produce fewer streamlines than requested. Tracking stops with an error if
a direction has no accepted streamlines or the mean forward/reverse density
map has no voxels at or above the integer ceiling of 1% of the requested
streamline target. In cohort mode, that subject is skipped and reported.

## Outputs and reruns

- FOD products and tensor: `dMRI/`.
- Segmentation, tractograms, streamline masks, and metrics: `dMRI/Optic_Nerve/`.
- Aeye input/output directories: per subject for individual runs; shared at the
  subject root for `--all`.

Metrics include FA, RD, and AFD maps for the right, left, and combined masks,
plus `optic_tensor.csv` with mean non-zero metric values. See the stage scripts
for generated filenames.

MRtrix3 may refuse to overwrite existing files. Move existing outputs out of
the way before rerunning a stage. Cohort reruns also require clean Aeye
directories; move previous Aeye inputs and predictions before starting.

## License and external software

This repository's code is released under the [BSD Zero Clause License
(0BSD)](./LICENSE). This license does not apply to external software or models.
The Aeye image/model is not redistributed here and is subject to an academic,
non-commercial research license. Review the [Aeye
license](https://github.com/jaimebarran/a-eye/blob/main/LICENSE.txt) before
use, and cite the [Aeye publication](https://doi.org/10.1371/journal.pone.0352257)
when using its model.

## Usage of AI

Every line of the original project code used in the accompanying publication was written without AI. For the project, the code was run on the UZH ScienceCluster and in SLURM job format. AI assistance helped assemble and refine this
repository, which mainly included converting from SLURM job format to the more general version in this repository, but also code organization, documentation, and testing.
