// The look, as tuned on the tuning page (playground/melt.html, "Copy settings"). Tuned so that
// dark screens melt too, not only bright ones.
//
// Lengths and speeds are in tuning-page pixels: pixels of a 3584 x 2240 screenshot (a 16-inch
// MacBook Pro's Retina display). They are scaled by each display's height, so the melt looks the
// same on every display. Playground settings with no visible effect at these values (gloss with bump 0,
// refract 0, blow-out 0) are left out.

struct MeltSettings {
    static let referenceHeight: Float = 2240

    // Timing
    var delay: Float = 0            // still before melting (s)
    var buildUp: Float = 1          // ramp-up time (s)

    // Waterfalls (new places every run)
    var wfSpacing: Float = 550
    var wfCover: Float = 0.27
    var wfEdge: Float = 0.5
    var wfStagger: Float = 0
    var brightPow: Float = 0.5
    var dripVar: Float = 0.4

    // Liquid
    var gravity: Float = 605
    var maxSpeed: Float = 115
    var drag: Float = 8.8
    var wobble: Float = 0.05
    var smooth: Float = 1

    // The colour screen behind
    var bhSpeed: Float = 0.005
    var bhSpread: Float = 0.14
    var bhSat: Float = 0.54
    var bhBright: Float = 1

    // Colour of the whole melt
    var hue: Float = 0.17
    var hueSpeed: Float = 0.49
    var hueScale: Float = 0.5
    var chroma: Float = 5

    // Performance
    var fps: Double = 30            // frames per second while melting
    var restAfter: Double = 600     // seconds at full speed, then rest
    var restFPS: Double = 20        // frames per second when resting; each frame moves the same
                                    // amount, so the melt also slows to restFPS / fps of its speed
}
