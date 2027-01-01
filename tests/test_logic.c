// Host tests for common/LGLogic.h. Run by .github/workflows/build.yml before the Theos build:
//   cc -std=c99 -Wall -Wextra -o lg_logic tests/test_logic.c && ./lg_logic
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>

#include "../common/LGLogic.h"
#include "../common/XCMorph.h"

static int failures;

static void expectInt(const char *what, int got, int want) {
    if (got == want) return;
    fprintf(stderr, "FAIL %s: got %d, want %d\n", what, got, want);
    failures++;
}

static void expectClose(const char *what, double got, double want, double tolerance) {
    if (fabs(got - want) <= tolerance) return;
    fprintf(stderr, "FAIL %s: got %.4f, want %.4f\n", what, got, want);
    failures++;
}

int main(void) {
    expectClose("clamp low", lgClamp(-1.0, 0.0, 1.0), 0.0, 1e-9);
    expectClose("clamp high", lgClamp(2.0, 0.0, 1.0), 1.0, 1e-9);
    expectClose("clamp inside", lgClamp(0.34, 0.0, 1.0), 0.34, 1e-9);

    expectClose("round2 down", lgRound2(0.3449), 0.34, 1e-9);
    expectClose("round2 up", lgRound2(0.3451), 0.35, 1e-9);
    expectClose("round2 integer", lgRound2(46.0), 46.0, 1e-9);
    expectClose("round2 negative", lgRound2(-0.345), -0.35, 1e-9);

    // The page backdrop test: 0.4.19's 70 % rule, and no answer at all without a window height.
    expectInt("page high at 71%", lgIsPageHigh(710.0, 1000.0), 1);
    expectInt("page high at 70%", lgIsPageHigh(700.0, 1000.0), 0);
    expectInt("tile is not page high", lgIsPageHigh(299.0, 1000.0), 0);
    expectInt("no window height", lgIsPageHigh(500.0, 0.0), 0);

    // The crash-loop ladder: three resprings are user action, four are a loop.
    expectInt("3 starts", lgCrashLoopLevel(3), 0);
    expectInt("4 starts", lgCrashLoopLevel(4), 1);
    expectInt("7 starts", lgCrashLoopLevel(7), 1);
    expectInt("8 starts", lgCrashLoopLevel(8), 2);
    expectInt("100 starts", lgCrashLoopLevel(100), 2);

    // The list card's morph: starts on the tile, ends on the card, never rounder than a capsule.
    XCShape tile = { 94, 312, 142, 64, 32, 0 }, card = { 140, 400, 242, 300, 34, 0 };
    for (int closing = 0; closing < 2; closing++) {
        XCShape a = closing ? card : tile, b = closing ? tile : card;
        expectClose("morph start w", xcMorphAt(a, b, 0.0, closing).w, a.w, 1e-9);
        expectClose("morph end w", xcMorphAt(a, b, 1.0, closing).w, b.w, 1e-9);
        expectClose("morph end h", xcMorphAt(a, b, 1.0, closing).h, b.h, 1e-9);
        for (int i = 0; i <= 100; i++) {
            XCShape m = xcMorphAt(a, b, i / 100.0, closing);
            expectInt("morph radius capped", m.r <= (m.w < m.h ? m.w : m.h) / 2.0 + 1e-9, 1);
        }
    }
    {
        XCShape tile = { 90, 300, 150, 64, 32, 0 }, card = { 140, 330, 242, 190, 34, 0 };
        double rx, ry;
        XCShape pill = xcMorphAt(tile, card, 0.34, 0);
        xcCorner(pill, &rx, &ry);
        expectClose("open passes through a capsule: round ends", rx, (pill.w < pill.h ? pill.w : pill.h) / 2.0, 1e-9);
        XCShape bead = xcMorphAt(tile, card, 0.11, 0);
        expectInt("and starts from a bead smaller than the tile", bead.w < tile.w * 0.6 && bead.h <= tile.h, 1);
        xcCorner(xcMorphAt(tile, card, 1.0, 0), &rx, &ry);
        expectClose("tail at open start", xcTail(0.0, 0), 1.0, 1e-9);
        expectClose("tail gone when open", xcTail(1.0, 0), 0.0, 1e-9);
        expectClose("tail gone when closed", xcTail(1.0, 1), 0.0, 1e-9);
        double neck[12];
        expectClose("no neck on top of each other", xcNeck(0, 0, 10, 0, 0, 10, 1.0, neck), 0, 0);
        expectClose("neck", xcNeck(0, 0, 10, 0, 40, 20, 1.0, neck), 1, 0);
        expectClose("neck waist narrower than drop", fabs(neck[2]) < 10.0, 1, 0);
        expectClose("card corners at rest", rx, 34.0, 1e-9);
        for (int i = 0; i <= 100; i++) {
            XCShape m = xcMorphAt(card, tile, i / 100.0, 1);
            xcCorner(m, &rx, &ry);
            expectInt("corners fit", rx <= m.w / 2.0 + 1e-9 && ry <= m.h / 2.0 + 1e-9, 1);
        }
    }
    expectClose("menu below its tile top", xcMenuTop(200, 264, 200, 812), 192, 1e-9);
    expectClose("menu grows upwards", xcMenuTop(600, 664, 300, 812), 393, 1e-9);
    expectClose("menu stays on screen", xcMenuTop(100, 164, 760, 812), 50, 1e-9);

    if (failures) {
        fprintf(stderr, "logic: %d check(s) failed\n", failures);
        return 1;
    }
    puts("logic: all checks passed");
    return 0;
}
