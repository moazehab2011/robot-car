/*
 * Arduino UNO R4 WiFi — LED Matrix Show
 *
 * Cycles through 6 animations on the built-in 12x8 LED matrix:
 *   1. Bouncing ball with gravity + drag
 *   2. Matrix-style digital rain
 *   3. Pulsing heart
 *   4. Rotating spiral
 *   5. Scrolling text  "HELLO!"
 *   6. Plasma / sine wave field
 *
 * Build:  pio run -e r4wifi_ledmatrix -t upload
 */

#include <Arduino.h>
#include "Arduino_LED_Matrix.h"

ArduinoLEDMatrix matrix;

constexpr uint8_t W = 12;   // columns
constexpr uint8_t H = 8;    // rows

uint8_t frame[H][W];        // 0 = off, 1 = on

// ── helpers ──────────────────────────────────────────────────────────
void clearFrame() {
  for (uint8_t y = 0; y < H; ++y)
    for (uint8_t x = 0; x < W; ++x) frame[y][x] = 0;
}

void setPx(int x, int y, uint8_t v = 1) {
  if (x >= 0 && x < W && y >= 0 && y < H) frame[y][x] = v;
}

void render() { matrix.renderBitmap(frame, H, W); }

// ── 1. Bouncing ball ─────────────────────────────────────────────────
void sceneBouncingBall(uint32_t durationMs) {
  float x = 1.0f, y = 1.0f;
  float vx = 0.18f, vy = 0.0f;
  const float gravity = 0.04f;
  const float bounce  = 0.82f;

  uint32_t t0 = millis();
  while (millis() - t0 < durationMs) {
    vy += gravity;
    x  += vx;
    y  += vy;

    if (x <= 0)        { x = 0;       vx = -vx; }
    if (x >= W - 1)    { x = W - 1;   vx = -vx; }
    if (y >= H - 1)    { y = H - 1;   vy = -vy * bounce; vx *= 0.98f; }
    if (y <= 0)        { y = 0;       vy = -vy; }

    clearFrame();
    int ix = (int)x, iy = (int)y;
    setPx(ix,     iy);
    setPx(ix + 1, iy);
    setPx(ix,     iy + 1);
    setPx(ix + 1, iy + 1);
    render();
    delay(40);
  }
}

// ── 2. Matrix rain ───────────────────────────────────────────────────
void sceneMatrixRain(uint32_t durationMs) {
  int8_t drops[W];
  uint8_t speed[W];
  for (uint8_t x = 0; x < W; ++x) {
    drops[x] = -(int8_t)random(0, H * 2);
    speed[x] = random(1, 3);
  }

  uint32_t t0 = millis();
  uint32_t tick = 0;
  while (millis() - t0 < durationMs) {
    clearFrame();
    for (uint8_t x = 0; x < W; ++x) {
      for (int t = 0; t < 3; ++t) {
        int y = drops[x] - t;
        if (y >= 0 && y < H) setPx(x, y);
      }
      if ((tick % (4 - speed[x])) == 0) drops[x]++;
      if (drops[x] - 3 >= H) {
        drops[x] = -(int8_t)random(0, H);
        speed[x] = random(1, 3);
      }
    }
    render();
    delay(60);
    tick++;
  }
}

// ── 3. Pulsing heart ─────────────────────────────────────────────────
void sceneHeart(uint32_t durationMs) {
  static const uint8_t small[4][5] = {
    {0,1,0,1,0},
    {1,1,1,1,1},
    {0,1,1,1,0},
    {0,0,1,0,0}
  };
  static const uint8_t big[6][7] = {
    {0,1,1,0,1,1,0},
    {1,1,1,1,1,1,1},
    {1,1,1,1,1,1,1},
    {0,1,1,1,1,1,0},
    {0,0,1,1,1,0,0},
    {0,0,0,1,0,0,0}
  };

  auto drawSmall = [&]() {
    clearFrame();
    int ox = (W - 5) / 2, oy = (H - 4) / 2;
    for (int y = 0; y < 4; ++y)
      for (int x = 0; x < 5; ++x)
        if (small[y][x]) setPx(ox + x, oy + y);
  };
  auto drawBig = [&]() {
    clearFrame();
    int ox = (W - 7) / 2, oy = (H - 6) / 2;
    for (int y = 0; y < 6; ++y)
      for (int x = 0; x < 7; ++x)
        if (big[y][x]) setPx(ox + x, oy + y);
  };

  uint32_t t0 = millis();
  while (millis() - t0 < durationMs) {
    drawBig();   render(); delay(120);
    drawSmall(); render(); delay(80);
    drawBig();   render(); delay(80);
    drawSmall(); render(); delay(500);
  }
}

// ── 4. Rotating spiral ───────────────────────────────────────────────
void sceneSpiral(uint32_t durationMs) {
  uint32_t t0 = millis();
  float phase = 0;
  while (millis() - t0 < durationMs) {
    clearFrame();
    const float cx = (W - 1) / 2.0f;
    const float cy = (H - 1) / 2.0f;
    for (float r = 0.3f; r < 7.0f; r += 0.35f) {
      float a = phase + r * 1.1f;
      int x = (int)(cx + cosf(a) * r);
      int y = (int)(cy + sinf(a) * r * 0.6f);
      setPx(x, y);
    }
    render();
    phase += 0.25f;
    delay(60);
  }
}

// ── 5. Scrolling text ────────────────────────────────────────────────
struct Glyph { char c; uint8_t bits[5]; };
static const Glyph FONT[] = {
  {'H', {0x7F,0x08,0x08,0x08,0x7F}},
  {'E', {0x7F,0x49,0x49,0x49,0x41}},
  {'L', {0x7F,0x40,0x40,0x40,0x40}},
  {'O', {0x3E,0x41,0x41,0x41,0x3E}},
  {'!', {0x00,0x00,0x5F,0x00,0x00}},
  {' ', {0x00,0x00,0x00,0x00,0x00}},
};

const uint8_t* glyphFor(char c) {
  for (auto& g : FONT) if (g.c == c) return g.bits;
  return FONT[5].bits;
}

void sceneScrollText(uint32_t durationMs) {
  const char* msg = " HELLO! ";
  const int gap = 1;
  int totalCols = 0;
  for (const char* p = msg; *p; ++p) totalCols += 5 + gap;
  totalCols += W;

  uint32_t t0 = millis();
  int offset = 0;
  while (millis() - t0 < durationMs) {
    clearFrame();
    for (int col = 0; col < W; ++col) {
      int srcCol = col + offset;
      int cursor = 0;
      uint8_t bits = 0;
      for (const char* p = msg; *p; ++p) {
        const uint8_t* g = glyphFor(*p);
        if (srcCol >= cursor && srcCol < cursor + 5) {
          bits = g[srcCol - cursor];
          break;
        }
        cursor += 5 + gap;
      }
      for (int row = 0; row < 7; ++row) {
        if (bits & (1 << row)) setPx(col, row);
      }
    }
    render();
    delay(90);
    offset++;
    if (offset > totalCols) offset = 0;
  }
}

// ── 6. Plasma ────────────────────────────────────────────────────────
void scenePlasma(uint32_t durationMs) {
  uint32_t t0 = millis();
  float t = 0;
  while (millis() - t0 < durationMs) {
    clearFrame();
    for (int y = 0; y < H; ++y) {
      for (int x = 0; x < W; ++x) {
        float v = sinf(x * 0.6f + t)
                + sinf(y * 0.9f + t * 1.3f)
                + sinf((x + y) * 0.4f + t * 0.7f);
        if (v > 1.2f) setPx(x, y);
      }
    }
    render();
    t += 0.18f;
    delay(50);
  }
}

// ── setup / loop ─────────────────────────────────────────────────────
void setup() {
  matrix.begin();
  randomSeed(analogRead(A0));
  clearFrame();
  render();
}

void loop() {
  sceneBouncingBall(6000);
  sceneMatrixRain(6000);
  sceneHeart(6000);
  sceneSpiral(6000);
  sceneScrollText(7000);
  scenePlasma(6000);
}
