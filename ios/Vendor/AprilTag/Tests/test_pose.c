// Runs cp_process on a synthetic picture and prints the pose. Build: see run_tests.sh
#include <stdio.h>
#include <stdlib.h>
#include "cutter_pose.h"
#include "common/image_u8.h"
int main(int argc, char **argv) {
    image_u8_t *im = image_u8_create_from_pnm(argv[1]);
    if (!im) { printf("no image\n"); return 1; }
    cp_tag_model m[3] = {
        {0, {-0.05355, 0.049, -0.006}, {0, 1, 0}, {0, 0, 1}},
        {1, {0.05355, 0.049, -0.006}, {0, -1, 0}, {0, 0, 1}},
        {2, {0.0, 0.0819, 0.047}, {1, 0, 0}, {0, 0, 1}},
    };
    cp_params k = {1050, 1050, 640, 360, 0.040, 2, 2, 20, 2.0, 0, {0}};
    if (argc > 2) { k.has_prior = 1; for (int i = 0; i < 9; i++) k.prior_R[i] = atof(argv[2 + i]); }
    cp_detector *d = cp_detector_create();
    cp_result r;
    cp_process(d, im->buf, im->width, im->height, im->stride, m, 3, &k, &r);
    printf("tags %d used %d ok %d rms %.3f amb %d agree %.2fmm %.2fdeg detect %.1fms solve %.2fms\n",
           r.ntags, r.used, r.ok, r.rms_px, r.ambiguous, r.agree_mm, r.agree_deg, r.detect_ms, r.solve_ms);
    printf("R"); for (int i = 0; i < 9; i++) printf(" %.6f", r.R[i]);
    printf("\nt %.6f %.6f %.6f\n", r.t[0], r.t[1], r.t[2]);
    cp_detector_destroy(d);
    return 0;
}
