// cutter_pose.c — see include/cutter_pose.h.
//
// How the pose is found:
//   1. AprilTag finds the tags (tag36h11) and their corners.
//   2. For each known tag (largest first, up to 3), AprilTag's single-tag pose gives up to two
//      solutions (a small tag seen face-on can look the same tilted either way). Each is turned
//      into a cutter pose with that tag's place on the cutter.
//   3. Each candidate is refined against the corners of ALL known tags in view at once
//      (Levenberg–Marquardt on the pixel error), and the one with the smallest error wins.
//      With one tag and two similar answers, the one closest to the last good rotation wins.

#include "cutter_pose.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "apriltag.h"
#include "apriltag_pose.h"
#include "tag36h11.h"
#include "common/matd.h"

struct cp_detector {
    apriltag_detector_t *td;
    apriltag_family_t *tf;
};

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

cp_detector *cp_detector_create(void) {
    cp_detector *d = calloc(1, sizeof(*d));
    if (!d) return NULL;
    d->tf = tag36h11_create();
    d->td = apriltag_detector_create();
    apriltag_detector_add_family_bits(d->td, d->tf, 1);   // fix up to 1 bad bit (cheap on memory)
    d->td->quad_sigma = 0.0f;
    d->td->refine_edges = 1;
    d->td->decode_sharpening = 0.25;
    return d;
}

void cp_detector_destroy(cp_detector *d) {
    if (!d) return;
    apriltag_detector_destroy(d->td);
    tag36h11_destroy(d->tf);
    free(d);
}

// ---------------------------------------------------------------- small linear algebra

static void mat3_mul(const double *a, const double *b, double *out) {   // out = a·b
    double r[9];
    for (int i = 0; i < 3; i++)
        for (int j = 0; j < 3; j++)
            r[3 * i + j] = a[3 * i] * b[j] + a[3 * i + 1] * b[3 + j] + a[3 * i + 2] * b[6 + j];
    memcpy(out, r, sizeof(r));
}

static void mat3_mul_t(const double *a, const double *b, double *out) { // out = a·bᵀ
    double r[9];
    for (int i = 0; i < 3; i++)
        for (int j = 0; j < 3; j++)
            r[3 * i + j] = a[3 * i] * b[3 * j] + a[3 * i + 1] * b[3 * j + 1] + a[3 * i + 2] * b[3 * j + 2];
    memcpy(out, r, sizeof(r));
}

static void mat3_vec(const double *m, const double *v, double *out) {
    double r[3];
    for (int i = 0; i < 3; i++) r[i] = m[3 * i] * v[0] + m[3 * i + 1] * v[1] + m[3 * i + 2] * v[2];
    memcpy(out, r, sizeof(r));
}

/// Angle (radians) between two rotations.
static double rot_angle(const double *a, const double *b) {
    double r[9];
    mat3_mul_t(a, b, r);
    double c = (r[0] + r[4] + r[8] - 1) / 2;
    if (c > 1) c = 1;
    if (c < -1) c = -1;
    return acos(c);
}

/// Rotation for the small turn w (Rodrigues).
static void rodrigues(const double *w, double *R) {
    double th = sqrt(w[0] * w[0] + w[1] * w[1] + w[2] * w[2]);
    if (th < 1e-12) {
        double I[9] = {1, -w[2], w[1], w[2], 1, -w[0], -w[1], w[0], 1};
        memcpy(R, I, sizeof(I));
        return;
    }
    double k[3] = {w[0] / th, w[1] / th, w[2] / th};
    double c = cos(th), s = sin(th), v = 1 - c;
    R[0] = c + k[0] * k[0] * v;        R[1] = k[0] * k[1] * v - k[2] * s; R[2] = k[0] * k[2] * v + k[1] * s;
    R[3] = k[1] * k[0] * v + k[2] * s; R[4] = c + k[1] * k[1] * v;        R[5] = k[1] * k[2] * v - k[0] * s;
    R[6] = k[2] * k[0] * v - k[1] * s; R[7] = k[2] * k[1] * v + k[0] * s; R[8] = c + k[2] * k[2] * v;
}

/// Solves A·x = b (n ≤ 8) by Gaussian elimination with partial pivoting. Returns 0 if singular.
static int solve_linear(double *A, double *b, int n) {
    for (int c = 0; c < n; c++) {
        int p = c;
        for (int r = c + 1; r < n; r++)
            if (fabs(A[r * n + c]) > fabs(A[p * n + c])) p = r;
        if (fabs(A[p * n + c]) < 1e-15) return 0;
        if (p != c) {
            for (int k = 0; k < n; k++) { double t = A[c * n + k]; A[c * n + k] = A[p * n + k]; A[p * n + k] = t; }
            double t = b[c]; b[c] = b[p]; b[p] = t;
        }
        for (int r = c + 1; r < n; r++) {
            double f = A[r * n + c] / A[c * n + c];
            for (int k = c; k < n; k++) A[r * n + k] -= f * A[c * n + k];
            b[r] -= f * b[c];
        }
    }
    for (int c = n - 1; c >= 0; c--) {
        double s = b[c];
        for (int k = c + 1; k < n; k++) s -= A[c * n + k] * b[k];
        b[c] = s / A[c * n + c];
    }
    return 1;
}

// ---------------------------------------------------------------- model points

static const double CORNER_SIGN[4][2] = {{-1, 1}, {1, 1}, {1, -1}, {-1, -1}};

static void corner_point(const cp_tag_model *m, double half, int k, double *out) {
    for (int i = 0; i < 3; i++)
        out[i] = m->c[i] + half * (CORNER_SIGN[k][0] * m->x[i] + CORNER_SIGN[k][1] * m->y[i]);
}

/// Rotation tag → cutter (columns x, y, z = x × y).
static void tag_rotation(const cp_tag_model *m, double *R) {
    double z[3] = {m->x[1] * m->y[2] - m->x[2] * m->y[1],
                   m->x[2] * m->y[0] - m->x[0] * m->y[2],
                   m->x[0] * m->y[1] - m->x[1] * m->y[0]};
    for (int i = 0; i < 3; i++) { R[3 * i] = m->x[i]; R[3 * i + 1] = m->y[i]; R[3 * i + 2] = z[i]; }
}

typedef struct {
    double X[3];   // point on the cutter (meters)
    double u, v;   // where it was seen (pixels)
} corr_t;

#define CP_MAX_CORR (4 * CP_MAX_TAGS)

static double reproj_rms(const corr_t *c, int n, const double *R, const double *t, const cp_params *k,
                         int *behind) {
    double sum = 0;
    *behind = 0;
    for (int i = 0; i < n; i++) {
        double p[3];
        mat3_vec(R, c[i].X, p);
        p[0] += t[0]; p[1] += t[1]; p[2] += t[2];
        if (p[2] < 0.02) { *behind = 1; return 1e9; }
        double du = k->fx * p[0] / p[2] + k->cx - c[i].u;
        double dv = k->fy * p[1] / p[2] + k->cy - c[i].v;
        sum += du * du + dv * dv;
    }
    return sqrt(sum / n);
}

/// Levenberg–Marquardt on the pixel error. R, t are updated in place. Returns the final rms.
static double refine(const corr_t *c, int n, double *R, double *t, const cp_params *k) {
    double lambda = 1e-3;
    int behind;
    double err = reproj_rms(c, n, R, t, k, &behind);
    if (behind) return err;
    for (int it = 0; it < 30; it++) {
        double JtJ[36] = {0}, Jtr[6] = {0};
        for (int i = 0; i < n; i++) {
            double Y[3];
            mat3_vec(R, c[i].X, Y);
            double p[3] = {Y[0] + t[0], Y[1] + t[1], Y[2] + t[2]};
            double iz = 1 / p[2];
            double ru = k->fx * p[0] * iz + k->cx - c[i].u;
            double rv = k->fy * p[1] * iz + k->cy - c[i].v;
            // d(pixel)/d(p)
            double du[3] = {k->fx * iz, 0, -k->fx * p[0] * iz * iz};
            double dv[3] = {0, k->fy * iz, -k->fy * p[1] * iz * iz};
            // d(p)/d(w) = -[Y]x (turn applied on the left), d(p)/d(t) = I
            double Ju[6], Jv[6];
            Ju[0] = du[1] * Y[2] - du[2] * Y[1];
            Ju[1] = du[2] * Y[0] - du[0] * Y[2];
            Ju[2] = du[0] * Y[1] - du[1] * Y[0];
            Jv[0] = dv[1] * Y[2] - dv[2] * Y[1];
            Jv[1] = dv[2] * Y[0] - dv[0] * Y[2];
            Jv[2] = dv[0] * Y[1] - dv[1] * Y[0];
            for (int a = 0; a < 3; a++) { Ju[3 + a] = du[a]; Jv[3 + a] = dv[a]; }
            for (int a = 0; a < 6; a++) {
                Jtr[a] += Ju[a] * ru + Jv[a] * rv;
                for (int b = 0; b < 6; b++) JtJ[6 * a + b] += Ju[a] * Ju[b] + Jv[a] * Jv[b];
            }
        }
        int improved = 0;
        for (int tries = 0; tries < 6 && !improved; tries++) {
            double A[36], b[6];
            memcpy(A, JtJ, sizeof(A));
            for (int a = 0; a < 6; a++) { A[7 * a] *= 1 + lambda; b[a] = -Jtr[a]; }
            if (!solve_linear(A, b, 6)) { lambda *= 10; continue; }
            double dR[9], R2[9], t2[3];
            rodrigues(b, dR);
            mat3_mul(dR, R, R2);
            for (int a = 0; a < 3; a++) t2[a] = t[a] + b[3 + a];
            double e2 = reproj_rms(c, n, R2, t2, k, &behind);
            if (!behind && e2 < err) {
                memcpy(R, R2, sizeof(R2));
                memcpy(t, t2, sizeof(t2));
                double step = sqrt(b[0] * b[0] + b[1] * b[1] + b[2] * b[2] + b[3] * b[3] + b[4] * b[4] + b[5] * b[5]);
                improved = 1;
                lambda = fmax(lambda / 10, 1e-7);
                if (err - e2 < 1e-6 || step < 1e-9) { err = e2; return err; }
                err = e2;
            } else {
                lambda *= 10;
            }
        }
        if (!improved) break;
    }
    return err;
}

/// Homography from tag coordinates ((-1,1), (1,1), (1,-1), (-1,-1)) to the corners (h33 = 1).
static matd_t *corner_homography(const double p[4][2]) {
    double A[64], b[8];
    for (int i = 0; i < 4; i++) {
        double x = CORNER_SIGN[i][0], y = CORNER_SIGN[i][1], u = p[i][0], v = p[i][1];
        double r0[8] = {x, y, 1, 0, 0, 0, -u * x, -u * y};
        double r1[8] = {0, 0, 0, x, y, 1, -v * x, -v * y};
        memcpy(&A[16 * i], r0, sizeof(r0));
        memcpy(&A[16 * i + 8], r1, sizeof(r1));
        b[2 * i] = u;
        b[2 * i + 1] = v;
    }
    if (!solve_linear(A, b, 8)) return NULL;
    return matd_create_data(3, 3, (double[]){b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], 1});
}

/// Up to two cutter poses from one tag. Returns how many were written.
static int tag_candidates(const cp_tag *tag, const cp_tag_model *m, const cp_params *k,
                          double Rs[2][9], double ts[2][3], double errs[2]) {
    apriltag_detection_t det;
    memset(&det, 0, sizeof(det));
    det.id = tag->id;
    memcpy(det.p, tag->p, sizeof(det.p));
    det.H = corner_homography(tag->p);
    if (!det.H) return 0;
    apriltag_detection_info_t info = {&det, k->tag_size, k->fx, k->fy, k->cx, k->cy};
    apriltag_pose_t poses[2] = {{0}};
    double err[2];
    estimate_tag_pose_orthogonal_iteration(&info, &err[0], &poses[0], &err[1], &poses[1], 50);
    matd_destroy(det.H);

    double Rtc[9];   // tag → cutter
    tag_rotation(m, Rtc);
    int n = 0;
    for (int s = 0; s < 2; s++) {
        if (!poses[s].R) continue;
        if (poses[s].t && isfinite(err[s])) {
            // camera ← tag  (R_ct, t_ct);  cutter → camera = R_ct · R_tcᵀ ;  t = t_ct − R · c
            double Rct[9];
            for (int i = 0; i < 9; i++) Rct[i] = MATD_EL(poses[s].R, i / 3, i % 3);
            mat3_mul_t(Rct, Rtc, Rs[n]);
            double Rc[3];
            mat3_vec(Rs[n], m->c, Rc);
            for (int i = 0; i < 3; i++) ts[n][i] = MATD_EL(poses[s].t, i, 0) - Rc[i];
            errs[n] = err[s];
            n++;
        }
        matd_destroy(poses[s].R);
        if (poses[s].t) matd_destroy(poses[s].t);
    }
    return n;
}

static const cp_tag_model *find_model(const cp_tag_model *models, int nmodels, int id) {
    for (int i = 0; i < nmodels; i++)
        if (models[i].id == id) return &models[i];
    return NULL;
}

static double tag_area(const cp_tag *t) {
    double a = 0;
    for (int i = 0; i < 4; i++) {
        int j = (i + 1) % 4;
        a += t->p[i][0] * t->p[j][1] - t->p[j][0] * t->p[i][1];
    }
    return fabs(a) / 2;
}

/// Best pose using only one tag's corners (for the agreement check).
static int single_tag_pose(const cp_tag *tag, const cp_tag_model *m, const cp_params *k, double *R, double *t) {
    double Rs[2][9], ts[2][3], errs[2];
    int n = tag_candidates(tag, m, k, Rs, ts, errs);
    if (n == 0) return 0;
    corr_t c[4];
    for (int q = 0; q < 4; q++) {
        corner_point(m, k->tag_size / 2, q, c[q].X);
        c[q].u = tag->p[q][0];
        c[q].v = tag->p[q][1];
    }
    double best = 1e18;
    for (int s = 0; s < n; s++) {
        double e = refine(c, 4, Rs[s], ts[s], k);
        if (e < best) { best = e; memcpy(R, Rs[s], sizeof(Rs[s])); memcpy(t, ts[s], sizeof(ts[s])); }
    }
    return 1;
}

int cp_solve(const cp_tag *tags, int ntags, const cp_tag_model *models, int nmodels,
             const cp_params *k, cp_result *out) {
    double start = now_ms();
    out->ok = 0;
    out->used = 0;
    out->ambiguous = 0;
    out->agree_mm = -1;
    out->agree_deg = -1;
    out->rms_px = 0;

    // Known tags, largest in the picture first
    int order[CP_MAX_TAGS];
    int nk = 0;
    for (int i = 0; i < ntags && nk < CP_MAX_TAGS; i++) {
        if (tags[i].margin < k->min_margin) continue;
        if (!find_model(models, nmodels, tags[i].id)) continue;
        int dup = 0;   // the same ID twice: keep the first (larger margin comes first from AprilTag)
        for (int j = 0; j < nk; j++) if (tags[order[j]].id == tags[i].id) dup = 1;
        if (!dup) order[nk++] = i;
    }
    for (int a = 0; a < nk; a++)
        for (int b = a + 1; b < nk; b++)
            if (tag_area(&tags[order[b]]) > tag_area(&tags[order[a]])) { int t = order[a]; order[a] = order[b]; order[b] = t; }
    if (nk == 0) { out->solve_ms = now_ms() - start; return 0; }

    corr_t c[CP_MAX_CORR];
    int nc = 0;
    double half = k->tag_size / 2;
    for (int j = 0; j < nk; j++) {
        const cp_tag *tag = &tags[order[j]];
        const cp_tag_model *m = find_model(models, nmodels, tag->id);
        out->used_ids[out->used++] = tag->id;
        for (int q = 0; q < 4; q++) {
            corner_point(m, half, q, c[nc].X);
            c[nc].u = tag->p[q][0];
            c[nc].v = tag->p[q][1];
            nc++;
        }
    }

    // Candidates from the three largest tags, each refined on all corners
    double candR[6][9], candT[6][3], candE[6];
    int ncand = 0;
    for (int j = 0; j < nk && j < 3; j++) {
        const cp_tag *tag = &tags[order[j]];
        double Rs[2][9], ts[2][3], errs[2];
        int n = tag_candidates(tag, find_model(models, nmodels, tag->id), k, Rs, ts, errs);
        for (int s = 0; s < n; s++) {
            memcpy(candR[ncand], Rs[s], sizeof(Rs[s]));
            memcpy(candT[ncand], ts[s], sizeof(ts[s]));
            candE[ncand] = refine(c, nc, candR[ncand], candT[ncand], k);
            ncand++;
        }
    }
    if (ncand == 0) { out->solve_ms = now_ms() - start; return 0; }

    int best = 0, second = -1;
    for (int i = 1; i < ncand; i++) if (candE[i] < candE[best]) best = i;
    for (int i = 0; i < ncand; i++) {
        if (i == best) continue;
        // a genuinely different answer (not the same one found from another tag)
        if (rot_angle(candR[i], candR[best]) < 0.05) continue;
        if (second < 0 || candE[i] < candE[second]) second = i;
    }
    // One tag only, and the other answer fits nearly as well: let the last good rotation decide
    if (nk == 1 && second >= 0 && candE[second] < k->max_rms_px && candE[second] < 3 * candE[best] + 0.3) {
        out->ambiguous = 1;
        if (k->has_prior && rot_angle(candR[second], k->prior_R) < rot_angle(candR[best], k->prior_R))
            best = second;
    }

    memcpy(out->R, candR[best], sizeof(out->R));
    memcpy(out->t, candT[best], sizeof(out->t));
    out->rms_px = candE[best];
    out->ok = candE[best] <= k->max_rms_px;

    // Agreement between tags: each tag's own pose, compared at the cutter origin
    if (nk >= 2) {
        double Rj[CP_MAX_TAGS][9], tj[CP_MAX_TAGS][3];
        int have[CP_MAX_TAGS];
        for (int j = 0; j < nk; j++)
            have[j] = single_tag_pose(&tags[order[j]], find_model(models, nmodels, tags[order[j]].id), k, Rj[j], tj[j]);
        double mm = 0, deg = 0;
        for (int a = 0; a < nk; a++)
            for (int b = a + 1; b < nk; b++) {
                if (!have[a] || !have[b]) continue;
                double d = sqrt(pow(tj[a][0] - tj[b][0], 2) + pow(tj[a][1] - tj[b][1], 2) + pow(tj[a][2] - tj[b][2], 2));
                mm = fmax(mm, d * 1000);
                deg = fmax(deg, rot_angle(Rj[a], Rj[b]) * 180 / M_PI);
            }
        out->agree_mm = mm;
        out->agree_deg = deg;
    }
    out->solve_ms = now_ms() - start;
    return out->ok;
}

int cp_process(cp_detector *d, const uint8_t *gray, int width, int height, int stride,
               const cp_tag_model *models, int nmodels, const cp_params *k, cp_result *out) {
    memset(out, 0, sizeof(*out));
    out->agree_mm = -1;
    out->agree_deg = -1;
    if (!d) return 0;
    double start = now_ms();
    d->td->quad_decimate = k->decimate > 0 ? k->decimate : 2;
    d->td->nthreads = k->nthreads > 0 ? k->nthreads : 2;
    image_u8_t im = {.width = width, .height = height, .stride = stride, .buf = (uint8_t *)gray};
    zarray_t *dets = apriltag_detector_detect(d->td, &im);
    out->detect_ms = now_ms() - start;
    if (!dets) return 0;
    int n = zarray_size(dets);
    for (int i = 0; i < n && out->ntags < CP_MAX_TAGS; i++) {
        apriltag_detection_t *det;
        zarray_get(dets, i, &det);
        cp_tag *t = &out->tags[out->ntags++];
        t->id = det->id;
        memcpy(t->p, det->p, sizeof(t->p));
        t->center[0] = det->c[0];
        t->center[1] = det->c[1];
        t->margin = det->decision_margin;
        t->hamming = det->hamming;
    }
    apriltag_detections_destroy(dets);
    cp_solve(out->tags, out->ntags, models, nmodels, k, out);
    return out->ntags;
}
