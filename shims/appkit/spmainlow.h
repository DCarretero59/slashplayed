// When a main thread on the slow cores is raised to the fast ones (spmainlow.m). No calls into the system, so the tests
// run it as it is (shims/appkit/test/clock.m).
#pragma once

// How long into a frame's work the main thread is raised, ms, for the next frame. work: how long this frame's took, from
// one wait for a drawable to the next; period: how long there is. A frame that used most of its time has the next one
// raised a good deal sooner, one with time to spare a little later.
static double spml_adapt(double after, double period, double work) {
    if (work > 4 * period) return after;  // a loading screen, not a frame
    if (work > 0.85 * period) after -= 0.1 * period;
    else if (work < 0.7 * period) after += 0.01 * period;
    double most = 0.6 * period;
    return after < 0 ? 0 : after > most ? most : after;
}
