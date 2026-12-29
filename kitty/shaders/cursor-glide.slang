#language slang 2026
// The cursor glides to its new place the way a graphical Neovim front end animates it: each of
// its four corners rides a critically damped spring. A move of up to two cells on one line
// (typing) slides the whole cursor in SHORT_SECONDS. Any other move sends the corner that leads
// there at once and lets the others follow, the last one in LONG_SECONDS, so the cursor
// stretches towards its new place and then closes up.
//
// kitty has already drawn the cursor at the new place: it is taken out there until the moving
// shape covers it. kitty's own trail shape is not used, only its record of the last moves.
//
// kitty records a move only once the cursor has rested, which for a program that places the
// cursor by position (an editor) is some milliseconds after it has drawn the cursor at the new
// place. In that gap the cursor is somewhere this shader has not been told about: it is found by
// its colour and taken out, and the cursor is shown where the record still has it, so the glide
// starts from there without the cursor first flashing at its new place. For that the cursor
// colour in kitty.conf must not be a colour that text edges take on.

import kitty_custom_shader_types;

static const float SHORT_SECONDS = 0.04;
static const float LONG_SECONDS = 0.15;
// 1 sends the leading corner at once, 0 moves all corners together.
static const float TRAIL = 1.0;
// kitty reports a bar or underline cursor thinner than it draws it, and how much thicker it is
// drawn changes with the screen and the font size: its thickness is counted on screen, up to
// MAX_THICK pixels. Where it cannot be counted it is taken as BAR_SCALE times the reported one.
static const float BAR_SCALE = 2.0;
static const int MAX_THICK = 8;
// cursor_text_color of the theme in use (sRGB, 0..1): the colour of the letter inside a block cursor.
static const float3 CURSOR_TEXT = float3(0.4, 0.361, 0.329);
// Above 1 the glide plays that many times slower, to look at it.
static const float SLOW = 1.0;

// Moves older than this many seconds have come to rest.
static const float SETTLED = 0.6;
// For this long after a recorded move, a cursor missing from its recorded place is taken to have
// moved on (not to be hidden), and is shown at the recorded place.
static const float RECENT = 0.45;

float3
to_linear(float3 c) {
    return lerp(c / 12.92, pow((c + 0.055) / 1.055, float3(2.4)), step(float3(0.04045), c));
}

// left, right, top, bottom in pixels (y up), with a thin cursor made as thick as it is drawn:
// thick pixels, or a guess when thick is 0.
float4
place(float4 edge, float2 size, float thick) {
    float4 e = float4(edge.x * size.x, edge.y * size.x, edge.z * size.y, edge.w * size.y);
    float w = e.y - e.x, h = e.z - e.w;
    if (w < 0.3 * h) e.y = e.x + (thick > 0.0 ? thick : w * BAR_SCALE);
    else if (h < 0.3 * w) e.z = e.w + (thick > 0.0 ? thick : h * BAR_SCALE);
    return e;
}

// Corners in the order top-right, bottom-right, bottom-left, top-left.
float2
corner(float4 e, int c) {
    return float2(c < 2 ? e.y : e.x, (c == 0 || c == 3) ? e.z : e.w);
}

// The size of the cell a cursor sits in: a bar says nothing about its width, an underline nothing
// about its height.
float2
cell_of(float4 e) {
    float w = e.y - e.x, h = e.z - e.w;
    return float2(w < 0.3 * h ? 0.45 * h : w, h < 0.3 * w ? w / 0.45 : h);
}

// How long each corner takes for the move from one place to another.
float4
corner_seconds(float4 from, float4 to) {
    float2 cell = cell_of(to);
    float2 centre = float2(to.x, to.w) + 0.5 * cell;
    float4 align = float4(1.0);
    bool is_short = true;
    for (int c = 0; c < 4; c++) {
        float2 travel = corner(to, c) - corner(from, c);
        float2 jump = travel / cell;
        if (abs(jump.x) > 2.001 || abs(jump.y) > 0.001) is_short = false;
        float2 out = (corner(to, c) - centre) / cell;
        if (length(travel) > 1e-3 && length(out) > 1e-3) align[c] = dot(normalize(travel), normalize(out));
    }
    if (is_short) return float4(SHORT_SECONDS);
    float low = min(min(align.x, align.y), min(align.z, align.w));
    float high = max(max(align.x, align.y), max(align.z, align.w));
    float4 lead = high - low > 1e-4 ? saturate((align - low) / (high - low)) : float4(1.0);
    return lerp(float4(LONG_SECONDS), float4(LONG_SECONDS * saturate(1.0 - TRAIL)), lead);
}

// How much of the pixel at p the shape c0, c1, c2, c3 covers (clockwise, in pixels, y up).
float
shape_cover(float2 p, float2 corners[4]) {
    float outside = -1e6;
    for (int i = 0; i < 4; i++) {
        float2 a = corners[i], e = corners[(i + 1) % 4] - a;
        float len = length(e);
        if (len < 1e-3) continue;
        outside = max(outside, (e.x * (p.y - a.y) - e.y * (p.x - a.x)) / len);
    }
    return saturate(0.5 - outside);
}

public float4
fragment_main(float4 color, KittyTextures t, KittyCustomShaderData d) {
    float newest = d.cursor_trail_history_age[0][0];
    if (newest < 0.0) return color;
    float2 size = float2(d.viewport_size_pixels);
    float2 p = t.pos * size;
    float3 cursor = d.cursor_color.rgb;

    // The place the record has the cursor at (a thin cursor with a guessed thickness for now), and
    // what is drawn there: a filled cursor, the outline of a window without focus, or neither.
    float4 guess = place(d.cursor_trail_history_to[0], size, 0.0);
    float2 inset = min(float2(3.5), 0.5 * float2(guess.y - guess.x, guess.z - guess.w));
    float3 inside = t.backbuffer.Sample(float2(guess.x + inset.x, guess.z - inset.y) / size).rgb;
    bool filled = d.cursor_color.a >= 0.99 && distance(inside, cursor) <= 0.06;
    if (filled && newest > SETTLED * SLOW) return color;
    bool outline = !filled && distance(t.backbuffer.Sample(float2(guess.x + 0.5, guess.z - 0.5) / size).rgb, cursor) <= 0.06;
    if (outline) return color;

    // The recorded moves that are still under way, oldest first.
    int oldest = -1;
    float4 box = float4(1e9, -1e9, -1e9, 1e9);
    for (int i = 0; i < 8; i++) {
        float age = d.cursor_trail_history_age[i / 4][i % 4];
        if (age < 0.0 || age > SETTLED * SLOW) break;
        oldest = i;
        float4 from = place(d.cursor_trail_history_from[i], size, 0.0), to = place(d.cursor_trail_history_to[i], size, 0.0);
        box = float4(min(box.x, min(from.x, to.x)), max(box.y, max(from.y, to.y)), max(box.z, max(from.z, to.z)), min(box.w, min(from.w, to.w)));
    }
    float pad = 4.0 + float(MAX_THICK);
    bool near = oldest >= 0 && p.x >= box.x - pad && p.x <= box.y + pad && p.y <= box.z + pad && p.y >= box.w - pad;
    if (filled && !near) return color;

    bool bar = guess.y - guess.x < 0.3 * (guess.z - guess.w);
    bool thin = bar || guess.z - guess.w < 0.3 * (guess.y - guess.x);

    // How thick a thin cursor is drawn there: its pixels counted from the edge that stays put.
    float thick = 0.0;
    if (thin && filled) {
        float2 first = bar ? float2(guess.x + 0.5, guess.z - inset.y) : float2(guess.x + inset.x, guess.w + 0.5);
        float2 next = bar ? float2(1.0, 0.0) : float2(0.0, 1.0);
        for (int i = 0; i < MAX_THICK; i++) {
            if (distance(t.backbuffer.Sample((first + float(i) * next) / size).rgb, cursor) > 0.06) break;
            thick += 1.0;
        }
    }

    // A bar that is not at the recorded place is looked for along its line, up to 2.5 cells either
    // side (typing): finding it tells that it has moved on, and how thick it is drawn.
    // Rightward first (forward typing) with early break once the bar ends.
    bool found = false;
    bool around = p.x >= guess.x - 1.0 && p.x <= guess.x + float(MAX_THICK) && p.y <= guess.z && p.y >= guess.w;
    if (bar && !filled && (near || around)) {
        float reach = 2.5 * cell_of(guess).x;
        float run = 0.0, longest = 0.0;
        int right_count = min(int(reach) + MAX_THICK, 128);
        for (int i = 0; i < right_count; i++) {
            float2 at_x = float2(guess.x + 0.5 + float(i), guess.z - inset.y);
            if (distance(t.backbuffer.Sample(at_x / size).rgb, cursor) <= 0.06) {
                run += 1.0;
                longest = max(longest, run);
            } else if (longest > 0.0) {
                break;
            }
        }
        if (longest == 0.0) {
            int left_count = min(int(reach), 128);
            for (int i = 1; i <= left_count; i++) {
                float2 at_x = float2(guess.x + 0.5 - float(i), guess.z - inset.y);
                if (distance(t.backbuffer.Sample(at_x / size).rgb, cursor) <= 0.06) {
                    run += 1.0;
                    longest = max(longest, run);
                } else if (longest > 0.0) {
                    break;
                }
            }
        }
        found = longest > 0.0;
        if (longest <= float(MAX_THICK)) thick = longest;
    }
    float4 now = place(d.cursor_trail_history_to[0], size, thick);
    bool at_place = p.x >= now.x && p.x <= now.y && p.y <= now.z && p.y >= now.w;

    // Each corner starts at rest where the oldest of those moves began, and every later move pulls
    // it towards a new place from wherever it has got to, keeping its speed.
    float cover = at_place ? 1.0 : 0.0;
    bool flying = false;
    if (near) {
        // A corner whose time is no longer than one frame is simply there.
        float instant = max(d.time_since_last_render / SLOW, 1e-3);
        float2 at[4], speed[4];
        float4 start = place(d.cursor_trail_history_from[oldest], size, thick);
        for (int c = 0; c < 4; c++) { at[c] = corner(start, c); speed[c] = float2(0.0); }
        for (int i = oldest; i >= 0; i--) {
            float4 from = place(d.cursor_trail_history_from[i], size, thick), to = place(d.cursor_trail_history_to[i], size, thick);
            float age = d.cursor_trail_history_age[i / 4][i % 4];
            float until = i > 0 ? d.cursor_trail_history_age[(i - 1) / 4][(i - 1) % 4] : 0.0;
            float time = (age - until) / SLOW;
            float4 seconds = corner_seconds(from, to);
            for (int c = 0; c < 4; c++) {
                float2 target = corner(to, c);
                if (seconds[c] <= instant) { at[c] = target; speed[c] = float2(0.0); continue; }
                float omega = 4.0 / seconds[c];
                float2 a = target - at[c];
                float2 b = a * omega + speed[c];
                float fade = exp(-omega * time);
                at[c] = target - (a + b * time) * fade;
                speed[c] = fade * (b - (a + b * time) * omega);
            }
        }
        for (int c = 0; c < 4; c++) if (distance(at[c], corner(now, c)) > 0.5) flying = true;
        if (flying) cover = shape_cover(p, at);
    }

    float window_right = (d.active_window_geometry.x + d.active_window_geometry.z) * size.x;

    if (filled) {
        // The cursor is where the record has it. At rest that is all there is to show.
        if (!flying) return color;
        if (!at_place) return float4(lerp(color.rgb, cursor, cover), color.a);
        // The cell's background, read just beside the recorded place.
        float2 beside = now.y + 2.5 < window_right ? float2(now.y + 1.5, now.z - 0.5) : float2(now.x - 1.5, now.z - 0.5);
        float3 background = t.backbuffer.Sample(beside / size).rgb;
        float3 plain;
        if (thin) {
            // A bar or underline lies over the letter: only its own pixels go.
            plain = distance(color.rgb, cursor) <= 0.1 ? background : color.rgb;
        } else {
            // A block shows the letter in a second colour: how much of the letter a pixel has
            // is read from where it lies between the two.
            float3 to_text = to_linear(CURSOR_TEXT) - cursor;
            float letter = saturate(dot(color.rgb - cursor, to_text) / max(dot(to_text, to_text), 1e-6));
            plain = lerp(background, d.foreground.rgb, letter);
        }
        return float4(lerp(plain, color.rgb, cover), color.a);
    }

    // The cursor is not where the record has it: hidden, blinked off, or moved on with the move
    // not recorded yet. Wherever it is drawn, it goes: this pixel is shown as its cell would look
    // without a cursor. Cells are counted from the recorded place.
    float2 cell = cell_of(now);
    float3 under = color.rgb;
    if (thin) {
        // A bar or underline has no letter in it: its own pixels take the cell's background,
        // read from the cell's top row a little to the side.
        if (distance(color.rgb, cursor) <= 0.03) {
            float top = now.w + (floor((p.y - now.w) / cell.y) + 1.0) * cell.y;
            float3 side = t.backbuffer.Sample(float2(p.x + float(MAX_THICK) + 0.5, top - 0.5) / size).rgb;
            under = distance(side, cursor) <= 0.06 ? d.active_window_background.rgb : side;
        }
    } else {
        // A block fills its cell: the cell is tested as the recorded place was, and unpicked the
        // same way.
        float2 low = float2(now.x, now.w) + floor((p - float2(now.x, now.w)) / cell) * cell;
        float top = low.y + cell.y;
        float3 mark = t.backbuffer.Sample(float2(low.x + inset.x, top - inset.y) / size).rgb;
        if (distance(mark, cursor) <= 0.06) {
            float2 side = low.x + cell.x + 2.5 < window_right ? float2(low.x + cell.x + 1.5, top - 0.5) : float2(low.x - 1.5, top - 0.5);
            float3 to_text = to_linear(CURSOR_TEXT) - cursor;
            float letter = saturate(dot(color.rgb - cursor, to_text) / max(dot(to_text, to_text), 1e-6));
            under = lerp(t.backbuffer.Sample(side / size).rgb, d.foreground.rgb, letter);
        }
    }
    if (flying) return float4(lerp(under, cursor, cover), color.a);
    if (!at_place) return float4(under, color.a);

    // At rest, the recorded place shows the cursor if it has most likely just moved on: soon after
    // a recorded move, or when it is found drawn a few cells away. Otherwise it is hidden.
    bool moved = found || newest <= RECENT * SLOW;
    float2 probe = float2(now.x + inset.x, now.z - inset.y);
    for (int i = 1; i <= (thin ? 2 : 10) && !moved; i++) {
        for (int sign = -1; sign <= 1 && !moved; sign += 2) {
            moved = distance(t.backbuffer.Sample((probe + float2(float(i * sign) * cell.x, 0.0)) / size).rgb, cursor) <= 0.06;
        }
    }
    for (int i = 1; i <= 3 && !moved; i++) {
        for (int sign = -1; sign <= 1 && !moved; sign += 2) {
            moved = distance(t.backbuffer.Sample((probe + float2(0.0, float(i * sign) * cell.y)) / size).rgb, cursor) <= 0.06;
        }
    }
    return float4(moved ? cursor : under, color.a);
}
