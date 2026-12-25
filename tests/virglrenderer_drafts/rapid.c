/* SPDX-License-Identifier: Apache-2.0
 * The exact owned-window and diagnostic helpers from the cube patch stack.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "rapid.inc"

static const char *mode_var = "GB_VKCUBE_OWNED_RAPID_RESUME_V1";
static const char *wake_var = "GB_VKCUBE_HOST_WAKE_V1";
static const char *selections[][2] = {
    {"GB_VKCUBE_OWNED_RESIZE_V1", "owned-maximize-v1"},
    {"GB_VKCUBE_OWNED_FIXED_V1", "owned-fixed-v1"},
    {"GB_VKCUBE_OWNED_SOAK_V1", "owned-soak-v1"},
};

static void check_modes(void)
{
    assert(gb_owned_window_enabled() && gb_owned_window_alarm_seconds() == 240);
    assert(gb_owned_window_extent(3200, 2000));
    assert(gb_owned_window_arguments(true, 640, 480, 600));
    assert(!gb_owned_window_arguments(true, 640, 480, 601));
    assert(!gb_owned_window_arguments(true, 640, 480, 599));
    assert(!gb_owned_window_arguments(false, 640, 480, 600));
    assert(!gb_owned_window_arguments(true, 641, 480, 600));
    assert(!gb_rapid_external());
    assert(!setenv(wake_var, "incorrect", 1) && !gb_owned_window_arguments(true, 640, 480, 600));
    assert(!setenv(wake_var, "owned-stdin-v1", 1) && gb_owned_window_arguments(true, 640, 480, 600));
    assert(gb_rapid_external());
    for (unsigned i = 0; i < 3; i++) {
        assert(!setenv(selections[i][0], selections[i][1], 1));
        assert(!gb_owned_window_arguments(true, 640, 480, 600));
        assert(!unsetenv(selections[i][0]));
    }
    assert(!setenv(mode_var, "owned-rapid-resume-v10", 1) && !gb_owned_window_enabled());
    assert(!unsetenv(wake_var));
    for (unsigned i = 0; i < 3; i++) {
        assert(!setenv(selections[i][0], selections[i][1], 1));
        assert(gb_owned_window_alarm_seconds() == (i == 2 ? 660u : 90u));
        assert(gb_owned_window_arguments(true, 640, 480, i == 2 ? 1000000 : 2400));
        assert(!gb_owned_window_arguments(true, 640, 480, 600));
        assert(!unsetenv(selections[i][0]));
    }
}

static void bounds(void)
{
    struct gb_owned_resize_state s = {0};
    assert(!gb_owned_resize_extent(3201, 2000) && !gb_owned_resize_extent(3200, 2001));
    assert(!gb_owned_resize_configure(&s, -1, 480, false));
    assert(!gb_owned_resize_recreated(&s, true, 640, 480, 5));
    assert(!gb_owned_resize_recreated(&s, true, 640, 480, 0));
    for (unsigned i = 0; i < 16; i++)
        assert(gb_owned_resize_recreated(&s, true, 640, 480, 4));
    assert(!gb_owned_resize_recreated(&s, true, 640, 480, 4));
    for (unsigned i = 0; i < 64; i++)
        assert(gb_owned_resize_configure(&s, 640, 480, false));
    assert(!gb_owned_resize_configure(&s, 640, 480, false));
    assert(gb_owned_resize_action(&s, 400) == 1);
    assert(gb_owned_resize_sample(&s, 100) == 0);
    assert(!gb_owned_resize_completed(&s));
    assert(!gb_owned_fixed_configure(&s, 640, 480, true));
    struct gb_rapid_state r = {0};
    assert(!gb_rapid_resume(&r, 3000));
    assert(gb_rapid_tick(&r, &s, 2, true) == GB_REFUSE);
    r = (struct gb_rapid_state){.confirmed = 6, .issued = 6, .paused_frame = 60};
    assert(!gb_rapid_resume(&r, 1999) && !gb_rapid_resume(&r, 180001));
    assert(gb_rapid_resume(&r, 2000) && !gb_rapid_resume(&r, 2001));
    r.resumed = false;
    assert(gb_rapid_resume(&r, 180000));
}

static void drive(const char *mode)
{
    struct gb_owned_resize_state s = {.width = 640, .height = 480};
    struct gb_rapid_state r = {0};
    assert(gb_owned_resize_configure(&s, 640, 480, false));
    assert(gb_owned_resize_recreated(&s, false, 640, 480, 3));
    unsigned pauses = 0, last = 0;
    for (int32_t frame = 1; frame <= 600; frame++) {
        bool presented = strcmp(mode, "no_present") || r.issued == 0;
        int action = gb_rapid_tick(&r, &s, frame, presented);
        if (action == GB_REFUSE) {
            assert(strcmp(mode, "sequence"));
            if (!strcmp(mode, "unacknowledged"))
                assert(pauses == 1 && r.confirmed == 6 && frame == r.paused_frame + 1);
            else
                assert(r.confirmed == 0 && frame == r.sent_frame + 33);
            assert(!gb_rapid_complete(&r, &s));
            return;
        }
        if (action == GB_PAUSE) {
            assert(r.issued == 6 && r.confirmed == 6 && !pauses++);
            if (strcmp(mode, "unacknowledged"))
                assert(gb_rapid_resume(&r, 3000));
        } else if (action == GB_MAXIMIZE || action == GB_RESTORE) {
            assert((unsigned)frame - last >= 8);
            last = (unsigned)frame;
            assert(r.issued == r.confirmed + 1);
            bool max = action == GB_MAXIMIZE;
            assert(max == (bool)(r.issued & 1u));
            if (strcmp(mode, "stale_configure")) {
                assert(gb_owned_resize_configure(&s, max ? 1280 : 0, max ? 688 : 0, max));
            } else {
                s.currently_maximized = true;
                s.width = 1280;
                s.height = 688;
            }
            bool replaced = strcmp(mode, "no_replacement") != 0;
            assert(gb_owned_resize_recreated(&s, replaced, s.width, s.height, 4));
            gb_rapid_created(&r, &s, replaced, s.width + (strcmp(mode, "wrong_extent") ? 0 : 1),
                             s.height);
        } else
            assert(action == GB_IDLE);
        if (frame < 600)
            assert(!gb_rapid_complete(&r, &s));
    }
    assert(!strcmp(mode, "sequence") && pauses == 1 && s.recreations == 12);
    assert(gb_rapid_complete(&r, &s) && r.presents == 600 && r.after_resume >= 32);
    r.after_resume = 31;
    assert(!gb_rapid_complete(&r, &s));
    r.after_resume = 32;
    r.final_presents = 1;
    assert(!gb_rapid_complete(&r, &s));
}
int main(int argc, char **argv)
{
    assert(argc == 2);
    for (unsigned i = 0; i < 3; i++)
        assert(!unsetenv(selections[i][0]));
    assert(!unsetenv(wake_var));
    assert(!setenv(mode_var, "owned-rapid-resume-v1", 1));
    if (!strcmp(argv[1], "modes"))
        check_modes();
    else if (!strcmp(argv[1], "bounds"))
        bounds();
    else
        drive(argv[1]);
    printf("PASS %s\n", argv[1]);
    return 0;
}
