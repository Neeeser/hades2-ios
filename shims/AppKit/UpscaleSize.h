// The size of the real drawable MetalFX upscales into, kept apart from HadesDisplay.m so
// tools/tests/upscale_size_test.c can check it on the Mac.
#pragma once
#include <CoreGraphics/CGGeometry.h>
#include <math.h>
#include <objc/objc.h>

/// game: the size the game asked to draw at. bounds: the layer's size in points (zero before layout).
/// screen: the screen's scale. backing: the scale the game draws at.
static inline CGSize HadesUpscaleOutputSize(CGSize game, CGSize bounds, CGFloat screen, CGFloat backing)
{
    CGFloat factor = screen / backing;
    CGSize scaled = CGSizeMake(round(game.width * factor), round(game.height * factor));
    if (bounds.width <= 0) return scaled;
    // The layer's bounds give the screen's exact pixels, but during a rotation or a fold the game asks for the
    // new size before the bounds change, so they can still describe the old screen. They are used only when
    // they match what the game asked for; the game rounds its size, so a small difference still counts as a match.
    CGSize exact = CGSizeMake(round(bounds.width * screen), round(bounds.height * screen));
    BOOL matches = fabs(exact.width - scaled.width) <= scaled.width * 0.02 && fabs(exact.height - scaled.height) <= scaled.height * 0.02;
    return matches ? exact : scaled;
}
