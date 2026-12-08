// cutter_pose.h — HairBarbot: find tag36h11 tags in a grayscale picture and solve the
// cutter's pose from all the tags it sees.
//
// Written for BarBot's Cutter Track tab. Plain C on top of the AprilTag 3 library so it can
// be tested on a computer with synthetic pictures (see ios/Vendor/AprilTag/Tests/).
//
// Frames:
//   cutter frame: the CAD assembly's origin and axes, in meters.
//   camera frame: OpenCV convention, x right, y down, z forward (into the scene), in the
//                 picture exactly as passed in (no mirroring).
// Matrices are row-major 3×3. The pose maps cutter → camera: p_cam = R · p_cutter + t.

#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CP_MAX_TAGS 8

typedef struct cp_detector cp_detector;

/// One tag36h11 tag found in the picture (any ID, used or not).
typedef struct {
    int id;
    /// Corners in pixels, in AprilTag's order (tag coordinates (-1,1), (1,1), (1,-1), (-1,-1)).
    double p[4][2];
    double center[2];
    /// AprilTag's decision margin: higher = more confident. Tags below min_margin are ignored.
    float margin;
    int hamming;
} cp_tag;

/// Where one tag sits on the cutter. The tag's own frame (AprilTag's pose frame): x and y in the
/// tag's plane, z = x × y pointing into the plate. Corner k is at
///   c + (size/2)·(sx_k·x + sy_k·y),  (sx, sy) = (-1,1), (1,1), (1,-1), (-1,-1).
typedef struct {
    int id;
    double c[3];
    double x[3];
    double y[3];
} cp_tag_model;

typedef struct {
    double fx, fy, cx, cy;        // lens numbers for this picture, pixels
    double tag_size;              // edge of the black square, meters
    float decimate;               // AprilTag quad_decimate (1 = full size, 2 = half)
    int nthreads;
    float min_margin;             // ignore detections below this decision margin
    double max_rms_px;            // reject a pose whose corners land farther than this (rms)
    int has_prior;                // 1: prior_R is the last good rotation (used to pick between
    double prior_R[9];            //    the two mirror-like solutions a single tag can have)
} cp_params;

typedef struct {
    int ntags;
    cp_tag tags[CP_MAX_TAGS];
    int used;                     // tags that matched a model and went into the pose
    int used_ids[CP_MAX_TAGS];
    int ok;                       // 1 if a pose passed the checks
    double R[9];                  // cutter → camera rotation (row-major)
    double t[3];                  // cutter origin in the camera frame, meters
    double rms_px;                // corner reprojection error of the chosen pose
    int ambiguous;                // single tag, two good solutions: chosen by the prior
    double agree_mm;              // ≥ 2 tags: largest gap between single-tag poses at the
    double agree_deg;             //   cutter origin (mm) and in angle (deg); -1 otherwise
    double detect_ms, solve_ms;
} cp_result;

cp_detector *cp_detector_create(void);
void cp_detector_destroy(cp_detector *d);

/// Finds tags in `gray` (8-bit, `stride` bytes per row) and solves the cutter pose.
/// Returns the number of tags found. `out` is always filled.
int cp_process(cp_detector *d, const uint8_t *gray, int width, int height, int stride,
               const cp_tag_model *models, int nmodels, const cp_params *params, cp_result *out);

/// Solves the pose from corners alone (no detection). Exposed for tests.
int cp_solve(const cp_tag *tags, int ntags, const cp_tag_model *models, int nmodels,
             const cp_params *params, cp_result *out);

#ifdef __cplusplus
}
#endif
