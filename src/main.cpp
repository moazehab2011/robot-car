/*
 * EraX Robot Car — Full Firmware (R4 WiFi edition)
 * Motors  : TB6612FNG  PWMA=5 PWMB=6 AIN=7 BIN=8  STBY=3
 * Servo   : pin 10  (confirmed by auto-detect)
 * Sonar   : TRIG=13  ECHO=12
 * IR      : pin 9
 * Lines   : L=A2  M=A1  R=A0
 * WiFi    : built-in WiFiS3  →  TCP server port 3000
 *
 * Web commands:  0=STANDBY 1=MANUAL 2=OBSTACLE 3=LINE
 *                4=RADAR   5=FOLLOW 6=FASTSCAN 7=COP
 *                F/B/L/R/S = drive    + / - = speed
 *                W<nnn> = aim servo (e.g. W090)
 *
 * Phone app:     P = heartbeat, every 300 ms. Turns on TEL: telemetry, and
 *                the car stops if no P arrives for 1 second. While a drive
 *                button is held the app sends it with each P ("PF"), so the car
 *                carries on by itself once a Wi-Fi stall clears.
 *                V<nnn> = speed   O<nnn> = obstacle cm   T<nnn> = line threshold
 *                H = horn   J = tune   M<nnn> = sound 1-20 (through the motors)
 */

#include <Arduino.h>
#include <Servo.h>
#include <IRremote.hpp>
#include <WiFiS3.h>
#include <WDT.h>

// ── WiFi credentials ──────────────────────────────────────
#include "wifi_secrets.h"   // your Wi-Fi names and password: copy include/wifi_secrets.example.h
#define TCP_PORT   3000

WiFiServer tcpServer(TCP_PORT);
WiFiClient dataClient;          // the one connected Flask client

// ── Pins ──────────────────────────────────────────────────
#define PWMA      5
#define PWMB      6
#define AINP      7
#define BINP      8
#define STBY      3
#define SERVO_PIN 10
#define TRIG     13
#define ECHO     12
#define IR_PIN    9
#define LS       A2
#define MS       A1
#define RS       A0

// ── Modes ─────────────────────────────────────────────────
#define M_STANDBY  0
#define M_MANUAL   1
#define M_OBSTACLE 2
#define M_LINE     3
#define M_RADAR    4
#define M_FOLLOW   5
#define M_FASTSCAN 6
#define M_COP      7
const char* const MODE_NAMES[] = {
  "STANDBY", "MANUAL", "OBSTACLE", "LINE", "RADAR", "FOLLOW", "FASTSCAN", "COP"
};

// ── State ─────────────────────────────────────────────────
Servo         radar;
int           mode   = M_MANUAL;
int           spd    = 180;
char          manCmd = 'S';
bool          modeDirty = true;   // loop() runs enterMode() once when set

// Every mode change goes through here, so picking the same mode again also
// restarts it from a clean slate.
void setMode(int m) { mode = m; modeDirty = true; }

// ── Proximity guard ───────────────────────────────────────
bool          guardOn   = false;
unsigned long guardMs   = 0;
bool          guardWarn = false;
bool          guardBlocked = false;   // something under GUARD_BLOCK: forward is refused
int           guardDist    = 200;
unsigned long guardBeepMs  = 0;
#define GUARD_EVERY  180
#define GUARD_WARN    30
#define GUARD_BLOCK   10

// ── Table-edge (cliff) protection ─────────────────────────
// The three line sensors face the floor at the front of the car. With no floor
// under one there's nothing to reflect, so it reads even lower than black tape.
// Any sensor under edgeLow on two reads in a row = an edge: stop, back off, and
// refuse forward until all three see floor again. Spinning and reversing stay allowed.
#define EDGE_LOW_DEFAULT  90   // Calibrated 2026-11-10: lifted (no floor) read 44-51, the table
                               // read 199-353. Black tape not measured yet: if tape trips it,
                               // lower this (it must stay above "no floor").
#define EDGE_EVERY_MS     10   // sensor read period
#define EDGE_CONFIRM       2   // reads in a row that must say "no floor" before acting
#define EDGE_CLEAR_MS    150   // all three must see floor this long before forward is allowed again
#define EDGE_BACK_MS     200   // back-off time after an edge is found while going forward
#define EDGE_BACK_PWM    120   // back-off speed
#define EDGE_RAW_EVERY   500   // EDGE_RAW: report period in Manual and Standby, for calibrating
int           edgeLow      = EDGE_LOW_DEFAULT;
bool          edgeOn       = true;    // E000 turns it off, E001-E999 sets edgeLow and turns it on
bool          edgeBlocked  = false;   // an edge is under the car: forward is refused
bool          edgeBacking  = false;   // backing away from it right now
bool          edgeL = false, edgeM = false, edgeR = false;   // which sensors last saw no floor
int           edgeHits     = 0;
int           edgeRaw[3]   = {0, 0, 0};
bool          edgeFloorRun = false;   // all three seeing floor again, since edgeFloorMs
unsigned long edgeFloorMs  = 0;
unsigned long edgeMs       = 0;
unsigned long edgeBackMs   = 0;
unsigned long edgeRawMs    = 0;

// ── Cop mode ──────────────────────────────────────────────
bool          copLocked    = false;
int           copLockAngle = 90;
unsigned long copStatMs    = 0;
#define COP_STAT_EVERY 200

// ── Radar sweep ───────────────────────────────────────────
int           sAngle  = 90;
int           sDir    = 1;
unsigned long sLastMs = 0;
bool          sHold   = false;
unsigned long sHoldEnd= 0;
#define SWEEP_DEG    4
#define SWEEP_MS    45
#define IDLE_DIST_MS 150   // distance reports when the head isn't sweeping
#define FASTSCAN_MS 20
#define SCAN_DIST   40

// ── Status throttle ───────────────────────────────────────
unsigned long statMs  = 0;
#define STAT_EVERY 150

// ── Live tuning (set from the phone app) ──────────────────
int           lineThresh   = 350;
int           obstacleDist = 25;

// ── Phone app link: heartbeat + telemetry ─────────────────
// Only active after the app sends its first 'P', so the older
// web panel and keyboard_control.py behave exactly as before.
unsigned long loopStartMs = 0, slowestLoopMs = 0;   // loop timing, for the USB debug log
bool          hbActive  = false;
bool          appClient = false;   // this connection has sent P, so it's the phone app
unsigned long hbLastMs  = 0;
unsigned long telMs     = 0;
unsigned long rssiMs    = 0;
int           rssi      = 0;
int           motorL    = 0;
int           motorR    = 0;
#define HB_TIMEOUT 1000   // stop the motors after this long without a P
#define HB_DROP_MS 4000   // close the app's connection after this long
#define TEL_EVERY   200
#define RSSI_EVERY 2000

// ═════════════════════════════════════════════════════════
//  DUAL OUTPUT — sends to both USB Serial (debug) and TCP client (Flask)
// ═════════════════════════════════════════════════════════
// Every call into dataClient is a round trip over UART to the Wi-Fi chip,
// so the link state is cached and each line goes out as a single write.
bool          linkUp      = false;
unsigned long linkCheckMs = 0;
#define LINK_CHECK_MS 250

inline bool clientOk() { return linkUp; }

char txBuf[192];
int  txLen = 0;

void txAdd(const char* s) {
  while (*s && txLen < (int)sizeof(txBuf) - 3) txBuf[txLen++] = *s++;
}
void txSend() {
  txBuf[txLen++] = '\r';
  txBuf[txLen++] = '\n';
  // A failed write is noticed by the periodic connected() check in handleCommands.
  if (linkUp) dataClient.write((const uint8_t*)txBuf, txLen);
  txLen = 0;
}

void out(const char* s)   { Serial.print(s);   txAdd(s); }
void out(int v)           { char n[12]; itoa(v, n, 10); out(n); }
void outln(const char* s) { Serial.println(s); txAdd(s); txSend(); }
void outln(int v)         { char n[12]; itoa(v, n, 10); outln(n); }
void outnl()              { Serial.println();  txSend(); }

// ═════════════════════════════════════════════════════════
//  MOTORS
// ═════════════════════════════════════════════════════════
// Soft start for the self-driving modes: a wheel speeds up a little at a time,
// so the car doesn't jerk or spin its wheels. Slowing down, reversing and
// stopping are never delayed. Manual and Cop driving stay instant.
#define RAMP_PER_10MS  15   // PWM a wheel may gain per 10 ms (0 to 255 in about 170 ms)
#define RAMP_KICK      60   // a stopped wheel starts here at once, about where it begins to turn
#define RAMP_MAX_DT    50   // ms: a longer gap between calls counts as this much
#define MIN_DRIVE_PWM  (RAMP_KICK + 10)   // slowest a self-driving mode asks for, so the wheels still turn
unsigned long rampMs = 0;

// Raises a small self-driving speed to MIN_DRIVE_PWM, never above spd.
int driveFloor(int pwm) { return min(spd, max(pwm, MIN_DRIVE_PWM)); }

int rampToward(int cur, int target, int maxStep) {
  // Reversing or stopping: drop straight to zero, then build up the other way.
  if ((cur > 0 && target <= 0) || (cur < 0 && target >= 0)) cur = 0;
  if (abs(target) <= abs(cur)) return target;   // slowing down happens at once
  if (cur == 0) return constrain(target, -RAMP_KICK, RAMP_KICK);
  return target > 0 ? min(target, cur + maxStep) : max(target, cur - maxStep);
}

void go(int L, int R) {
  L = constrain(L, -255, 255);
  R = constrain(R, -255, 255);
  unsigned long now = millis();
  if (mode == M_OBSTACLE || mode == M_LINE || mode == M_FOLLOW) {
    unsigned long dt = min(now - rampMs, (unsigned long)RAMP_MAX_DT);
    int step = max(1, (int)(dt * RAMP_PER_10MS / 10));
    L = rampToward(motorL, L, step);
    R = rampToward(motorR, R, step);
  }
  rampMs = now;
  motorL = L;
  motorR = R;
  digitalWrite(STBY, HIGH);
  digitalWrite(AINP, R >= 0 ? HIGH : LOW);
  analogWrite(PWMA, constrain(abs(R), 0, 255));
  digitalWrite(BINP, L >= 0 ? HIGH : LOW);
  analogWrite(PWMB, constrain(abs(L), 0, 255));
}
void fwd() { go( spd,  spd); }
void bwd() { go(-spd, -spd); }
void lft() { go(-spd,  spd); }
void rgt() { go( spd, -spd); }
void stp() { digitalWrite(STBY, LOW); manCmd = 'S'; motorL = 0; motorR = 0; edgeBacking = false; }
// Like stp(), but keeps the held command, so the car moves again once it's allowed to.
void stopMotors() { digitalWrite(STBY, LOW); motorL = 0; motorR = 0; }

// The self-driving modes drive through here, so the proximity guard can refuse
// forward for them too (before, they pushed forward again every loop).
void guardRefuseForward();
void autoGo(int L, int R) {
  if (guardBlocked && L > 0 && R > 0) { guardRefuseForward(); return; }
  // Table edge: no forward at all. Line and Follow just wait until it's gone.
  if (edgeBlocked && (L + R > 0 || mode == M_LINE || mode == M_FOLLOW)) { stopMotors(); return; }
  go(L, R);
}

// ═════════════════════════════════════════════════════════
//  MOTOR SOUND — the motors are used as speakers
//  Reversing direction hundreds of times a second makes a tone, and the car
//  stays put because the pushes cancel out. Each pulse is kept short to limit
//  current, and notes are capped so the motors and driver chip stay cool.
//  This blocks, but only briefly: the main loop puts the motors back afterwards.
// ═════════════════════════════════════════════════════════
#define NOTE_MAX_MS 400
void motorNote(unsigned int hz, unsigned int ms) {
  WDT.refresh();   // long songs are many notes; each one counts as progress
  ms = min(ms, (unsigned int)NOTE_MAX_MS);
  unsigned long half = 500000UL / hz;
  unsigned long pulse = half * 2 / 5;     // on for 40% of each half-wave
  analogWrite(PWMA, 255);
  analogWrite(PWMB, 255);
  bool dir = false;
  unsigned long start = millis();
  while (millis() - start < ms) {
    dir = !dir;
    digitalWrite(AINP, dir ? HIGH : LOW);
    digitalWrite(BINP, dir ? HIGH : LOW);
    digitalWrite(STBY, HIGH);
    delayMicroseconds(pulse);
    digitalWrite(STBY, LOW);
    delayMicroseconds(half - pulse);
  }
  digitalWrite(STBY, LOW);
}

void playHorn() {
  motorNote(440, 180);
  delay(50);
  motorNote(554, 300);
}

void playTune() {
  motorNote(523, 130); delay(30);
  motorNote(659, 130); delay(30);
  motorNote(784, 130); delay(30);
  motorNote(1047, 260);
}

// ── Sound library ─ played with M<nnn>, e.g. M017 ─────────
// hz 0 is a rest. Keep each sound under about 3.5 seconds: the car can't read
// commands while one plays, and the rests give the motors time to cool.
struct Note { uint16_t hz; uint16_t ms; };
#define PLAY(a) playNotes(a, sizeof(a) / sizeof(a[0]))

void playNotes(const Note* notes, size_t count) {
  for (size_t i = 0; i < count; i++) {
    if (notes[i].hz == 0) delay(notes[i].ms);
    else { motorNote(notes[i].hz, notes[i].ms); delay(15); }
  }
}

void motorSweep(int fromHz, int toHz, int ms) {
  const int STEP_MS = 20;
  int steps = max(1, ms / STEP_MS);
  for (int i = 0; i <= steps; i++) {
    motorNote(fromHz + (long)(toHz - fromHz) * i / steps, STEP_MS);
  }
}

const Note S_BEEP[]    = {{1000,150}};
const Note S_DOUBLE[]  = {{1000,110},{0,80},{1000,110}};
const Note S_SIREN[]   = {{650,260},{900,260},{650,260},{900,260},{650,260},{900,260}};
const Note S_ALARM[]   = {{880,110},{0,90},{880,110},{0,90},{880,110},{0,90},{880,110},{0,90},{880,110},{0,90},{880,110}};
const Note S_ROBOT[]   = {{620,70},{1180,60},{430,90},{0,40},{980,60},{760,70},{1320,60},{0,50},{520,90},{1100,60},{680,80},{0,40},{1400,60},{450,110}};
const Note S_POWERUP[] = {{392,90},{523,90},{659,90},{784,90},{1047,220}};
const Note S_POWERDN[] = {{1047,90},{784,90},{659,90},{523,90},{392,240}};
const Note S_SUCCESS[] = {{659,110},{784,110},{1047,280}};
const Note S_ERROR[]   = {{220,240},{0,60},{165,380}};
const Note S_CRICKET[] = {{1800,35},{0,30},{1800,35},{0,30},{1800,35},{0,260},{1800,35},{0,30},{1800,35},{0,30},{1800,35},{0,260},{1800,35},{0,30},{1800,35},{0,30},{1800,35}};
const Note S_FANFARE[] = {{392,120},{523,120},{659,120},{784,240},{659,120},{784,360}};
const Note S_BIRTHDAY[]= {{392,130},{392,110},{440,260},{392,260},{523,260},{494,400},{0,80},{392,130},{392,110},{440,260},{392,260},{587,260},{523,400}};
const Note S_TWINKLE[] = {{523,200},{523,200},{784,200},{784,200},{880,200},{880,200},{784,380},{0,60},{698,200},{698,200},{659,200},{659,200},{587,200},{587,200},{523,380}};
const Note S_JINGLE[]  = {{659,160},{659,160},{659,320},{0,40},{659,160},{659,160},{659,320},{0,40},{659,160},{784,160},{523,220},{587,100},{659,400}};
const Note S_ODE[]     = {{659,190},{659,190},{698,190},{784,190},{784,190},{698,190},{659,190},{587,190},{523,190},{523,190},{587,190},{659,190},{659,280},{587,100},{587,380}};

void playSound(int id) {
  const char* name = nullptr;
  switch (id) {
    case 1:  playHorn();  name = "HORN";    break;
    case 2:  playTune();  name = "TUNE";    break;
    case 3:  PLAY(S_BEEP);     name = "BEEP";     break;
    case 4:  PLAY(S_DOUBLE);   name = "DOUBLE";   break;
    case 5:  PLAY(S_SIREN);    name = "SIREN";    break;
    case 6:
      for (int i = 0; i < 2; i++) { motorSweep(500, 1200, 500); motorSweep(1200, 500, 500); }
      name = "POLICE"; break;
    case 7:  PLAY(S_ALARM);    name = "ALARM";    break;
    case 8:  PLAY(S_ROBOT);    name = "ROBOT";    break;
    case 9:
      for (int i = 0; i < 3; i++) { motorSweep(1500, 250, 180); delay(60); }
      name = "LASER"; break;
    case 10: PLAY(S_POWERUP);  name = "POWERUP";  break;
    case 11: PLAY(S_POWERDN);  name = "POWERDOWN"; break;
    case 12: PLAY(S_SUCCESS);  name = "SUCCESS";  break;
    case 13: PLAY(S_ERROR);    name = "ERROR";    break;
    case 14:
      motorSweep(500, 1500, 260); delay(90); motorSweep(700, 1400, 200); motorSweep(1400, 500, 340);
      name = "WHISTLE"; break;
    case 15: PLAY(S_CRICKET);  name = "CRICKET";  break;
    case 16: PLAY(S_FANFARE);  name = "FANFARE";  break;
    case 17: PLAY(S_BIRTHDAY); name = "BIRTHDAY"; break;
    case 18: PLAY(S_TWINKLE);  name = "TWINKLE";  break;
    case 19: PLAY(S_JINGLE);   name = "JINGLE";   break;
    case 20: PLAY(S_ODE);      name = "ODE";      break;
    default: break;
  }
  if (name) { out("SOUND:"); outln(name); }
  else outln("SOUND:UNKNOWN");
}

// ═════════════════════════════════════════════════════════
//  ULTRASONIC
// ═════════════════════════════════════════════════════════
unsigned long sonarPingMs = 0;   // when the last ping went out, from any caller

// One raw reading. The radar sweeps, fast scan, cop mode and the guard use this:
// they ping often and want each reading as it is. 200 = nothing in range.
int getDist() {
  sonarPingMs = millis();
  digitalWrite(TRIG, LOW);  delayMicroseconds(2);
  digitalWrite(TRIG, HIGH); delayMicroseconds(10);
  digitalWrite(TRIG, LOW);
  long us = pulseIn(ECHO, HIGH, 23000);
  if (us == 0) return 200;
  return constrain((int)(us / 58), 0, 200);
}

// Filtered reading for the driving modes (obstacle, follow): the median of the
// last 3 pings, so a single stray echo or a missed echo (a lone 200) is thrown
// away. Still one ping per call, so it costs no more time than getDist(); the
// price is that a real change shows up one ping later.
#define SONAR_GAP_MS   25   // pinging sooner than this after the last ping can catch its echo
#define SONAR_STALE_MS 300  // history older than this is thrown away
int           sonarHist[3] = {200, 200, 200};
int           sonarMed     = 200;
unsigned long sonarMs      = 0;
bool          sonarReset   = true;   // start the history again (new mode, after a turn)

int median3(int a, int b, int c) {
  if (a > b) { int t = a; a = b; b = t; }
  if (b > c) b = c;
  return a > b ? a : b;
}

int getDistFiltered() {
  unsigned long now = millis();
  // Too soon after the last ping: hand back the last answer instead of pinging.
  if (!sonarReset && now - sonarPingMs < SONAR_GAP_MS) return sonarMed;
  int d = getDist();
  if (sonarReset || now - sonarMs > SONAR_STALE_MS) {
    sonarHist[0] = sonarHist[1] = sonarHist[2] = d;
    sonarReset = false;
  } else {
    sonarHist[0] = sonarHist[1];
    sonarHist[1] = sonarHist[2];
    sonarHist[2] = d;
  }
  sonarMs  = now;
  sonarMed = median3(sonarHist[0], sonarHist[1], sonarHist[2]);
  return sonarMed;
}

// ═════════════════════════════════════════════════════════
//  RADAR SWEEP
// ═════════════════════════════════════════════════════════
void radarStep() {
  unsigned long now = millis();
  if (now - sLastMs < SWEEP_MS) return;
  sLastMs = now;

  if (sHold) {
    if (now < sHoldEnd) {
      out(sAngle); out(","); outln(getDist());
      return;
    }
    sHold = false;
  }

  sAngle += sDir * SWEEP_DEG;
  if (sAngle >= 180) { sAngle = 180; sDir = -1; }
  if (sAngle <= 0)   { sAngle = 0;   sDir =  1; }
  radar.write(sAngle);

  out(sAngle); out(","); outln(getDist());
}

// ═════════════════════════════════════════════════════════
//  FAST SCAN
// ═════════════════════════════════════════════════════════
void fastScanStep() {
  unsigned long now = millis();
  if (now - sLastMs < FASTSCAN_MS) return;
  sLastMs = now;

  sAngle += sDir * SWEEP_DEG;
  if (sAngle >= 180) { sAngle = 180; sDir = -1; }
  if (sAngle <= 0)   { sAngle = 0;   sDir =  1; }
  radar.write(sAngle);

  int d = getDist();
  out(sAngle); out(","); outln(d);
  if (d < SCAN_DIST) {
    out("SCAN:ALERT,");
    out(sAngle); out(","); outln(d);
  }
}

// ═════════════════════════════════════════════════════════
//  MODES
// ═════════════════════════════════════════════════════════
// ── Line following ────────────────────────────────────────
// The three analog readings are turned into one line position, -1000 (under the
// left sensor) .. 0 (middle) .. +1000 (under the right sensor), and a PD controller
// slows the inside wheel to steer back over it. The side the line was last seen
// on is remembered: if the line is lost the car turns that way to find it again,
// and only stops if it stays lost for LINE_LOST_MS.
#define LINE_DT_MS        10   // controller update period
#define LINE_KP_PCT      150   // steering, as % of spd, with the line fully under an outer sensor
#define LINE_KD_PCT      300   // damping, as % of spd, per full-width swing of the line in LINE_DT_MS
#define LINE_SIDE_BAND   200   // position beyond this counts as "the line is off to that side"
#define LINE_SEARCH_PCT   60   // turning speed while searching, as % of spd
#define LINE_GAP_MS        0   // line vanished while centred: drive on slowly this long first. 0 = off.
                               // Opt-in for dashed tracks (try 250): it can drive off a table edge.
#define LINE_LOST_MS    1500   // give up and stop after the line has been lost this long
unsigned long lineCtlMs  = 0;
unsigned long lineLostMs = 0;      // when the line was lost
bool          lineEverSeen = false;   // seen at all since the mode started
bool          lineSeen   = false;
int           linePos    = 0;      // last position seen
int           lineSide   = 0;      // -1 left, +1 right, 0 not known yet

void doLine() {
  unsigned long now = millis();
  unsigned long dt  = now - lineCtlMs;
  if (dt < LINE_DT_MS) return;
  lineCtlMs = now;

  int rawL = analogRead(LS);
  int rawM = analogRead(MS);
  int rawR = analogRead(RS);
  bool L = rawL < lineThresh;
  bool M = rawM < lineThresh;
  bool R = rawR < lineThresh;

  if (L || M || R) {
    // All three on the line (a crossing or a wide patch): keep the last position
    // and no rate, so the car carries straight through without a jerk.
    int  pos  = linePos;
    long dPos = 0;
    if (!(L && M && R)) {
      // How dark each sensor is, less the lightest one (the floor), so the
      // position doesn't depend on the exact floor or line brightness.
      long dL = 1023 - rawL, dM = 1023 - rawM, dR = 1023 - rawR;
      long lo = min(dL, min(dM, dR));
      dL -= lo; dM -= lo; dR -= lo;
      long sum = dL + dM + dR;
      if (sum > 0) pos = (int)((dR - dL) * 1000 / sum);
      // No rate on the first update after finding the line, or it would kick.
      if (lineSeen) dPos = (long)(pos - linePos) * LINE_DT_MS / (long)dt;
    }
    lineSeen = true;
    lineEverSeen = true;
    linePos  = pos;
    if      (pos < -LINE_SIDE_BAND) lineSide = -1;
    else if (pos >  LINE_SIDE_BAND) lineSide =  1;

    // Positive = the line is to the right, so turn right by slowing the right wheel.
    long corr = ((long)pos * LINE_KP_PCT + dPos * LINE_KD_PCT) * spd / 100000L;
    int inner = max(-spd, spd - (int)min(labs(corr), 2L * spd));
    if (corr > 0) autoGo(spd, inner);
    else          autoGo(inner, spd);
  } else {
    if (lineSeen) { lineSeen = false; lineLostMs = now; }
    unsigned long lost = now - lineLostMs;
    if (!lineEverSeen || lost >= LINE_LOST_MS) {
      stp();   // never had the line, or it's gone for good
    } else if (abs(linePos) <= LINE_SIDE_BAND && lost < LINE_GAP_MS) {
      int g = driveFloor(spd / 2);
      autoGo(g, g);   // it was dead centre: probably a gap, keep going
    } else {
      int s    = driveFloor(spd * LINE_SEARCH_PCT / 100);
      int side = lineSide != 0 ? lineSide : 1;
      autoGo(s * side, -s * side);   // turn on the spot toward where it was
    }
  }

  if (now - statMs >= STAT_EVERY) {
    statMs = now;
    out("LINE:");
    out(L?"1":"0"); out(M?"1":"0"); outln(R?"1":"0");
    out("LINE_RAW:");
    out(rawL); out(",");
    out(rawM); out(",");
    outln(rawR);
  }
}

// ── Obstacle avoidance ────────────────────────────────────
// Runs as small steps from loop() instead of one long blocking manoeuvre, so
// commands, the heartbeat, the guard and the watchdog keep being serviced while
// it stops, looks left and right, backs up and turns.
#define OA_CENTER_MS       250   // on entering the mode: let the head reach centre before the first ping
#define OA_STOP_MS         150   // pause after stopping, before the head starts to look
#define OA_LOOK_MS          70   // settle time at each head position while looking
#define OA_RETURN_MS        50   // settle time at each head position on the way back to centre
#define OA_BACK_MS         350   // back-up time before turning
#define OA_SETTLE_MS       100   // pause between backing up and turning
#define OA_TURN_MS         500   // turn time toward the clearer side
#define OA_ESCAPE_BACK_MS  600   // both sides blocked: back up this long...
#define OA_ESCAPE_TURN_MS  700   // ...then turn right this long
#define OA_MIN_CLEAR        15   // cm of space a side needs before the car turns that way
enum OaState { OA_CENTER, OA_DRIVE, OA_PAUSE, OA_SCAN, OA_BACK, OA_SETTLE,
               OA_TURN_L, OA_TURN_R, OA_ESC_BACK, OA_ESC_TURN };
OaState       oaState = OA_DRIVE;
unsigned long oaMs    = 0;     // when the current step started
unsigned long oaDur   = 0;     // how long it lasts
int           oaLeg   = 0;     // scan: 0 = centre to left, 1 = left to right, 2 = back to centre
int           oaAngle = 90;
int           oaLeft  = 0;
int           oaRight = 0;

void oaStep(OaState s, unsigned long ms) { oaState = s; oaMs = millis(); oaDur = ms; }

void oaLook(int a, unsigned long settle) {
  oaAngle = a; sAngle = a; radar.write(a);
  oaStep(OA_SCAN, settle);
}

void oaDone() {
  stp();
  sonarReset = true;   // readings from before the turn point the wrong way now
  oaState = OA_DRIVE;
}

// A table edge under the front: turn away from it through the normal settle and
// turn steps. The side that saw no floor counts as blocked; if only the middle
// saw it, turn left; if both sides did, take the back-up-and-turn escape.
void oaEdgeTurn() {
  stopMotors();
  oaLeft  = edgeL ? 0 : 100;
  oaRight = edgeR ? 0 : 100;
  oaStep(OA_SETTLE, OA_SETTLE_MS);
}

void doObstacle() {
  bool due = millis() - oaMs >= oaDur;

  switch (oaState) {
    case OA_DRIVE: {
      // Still over an edge (say, after turning toward another one): keep turning away.
      if (edgeBlocked) { oaEdgeTurn(); return; }
      int d = getDistFiltered();
      if (d > obstacleDist) {
        autoGo(spd, spd);
        if (millis()-statMs >= STAT_EVERY) { statMs=millis(); out("OA:FWD,"); outln(d); }
        return;
      }
      stp();
      out("OA:OBSTACLE,"); outln(d);
      oaStep(OA_PAUSE, OA_STOP_MS);
      return;
    }

    case OA_CENTER:
      stopMotors();
      if (due) { sonarReset = true; oaState = OA_DRIVE; }
      return;

    case OA_PAUSE:
      stopMotors();
      if (due) { oaLeg = 0; oaLook(90, OA_LOOK_MS); }
      return;

    case OA_SCAN: {
      // Same head moves and angle,dist lines as before: 90..160, 160..20, 20..90.
      stopMotors();
      // Also wait out the echo of any other ping (the guard's) before this one.
      if (!due || millis() - sonarPingMs < SONAR_GAP_MS) return;
      int rd = getDist();
      out(oaAngle); out(","); outln(rd);
      if (oaLeg == 0) {
        if (oaAngle >= 160) { oaLeft = rd; oaLeg = 1; oaLook(160, OA_LOOK_MS); }
        else oaLook(oaAngle + 10, OA_LOOK_MS);
      } else if (oaLeg == 1) {
        if (oaAngle <= 20) { oaRight = rd; oaLeg = 2; oaLook(20, OA_RETURN_MS); }
        else oaLook(oaAngle - 10, OA_LOOK_MS);
      } else {
        if (oaAngle < 90) { oaLook(oaAngle + 10, OA_RETURN_MS); return; }
        out("OA:LEFT="); out(oaLeft);
        out(",RIGHT="); outln(oaRight);
        oaStep(OA_BACK, OA_BACK_MS);
      }
      return;
    }

    case OA_BACK:
      if (!due) { go(-spd, -spd); return; }
      stp();
      oaStep(OA_SETTLE, OA_SETTLE_MS);
      return;

    case OA_SETTLE:
      stopMotors();
      if (!due) return;
      if (oaLeft >= oaRight && oaLeft > OA_MIN_CLEAR) {
        outln("OA:TURN_LEFT");
        oaStep(OA_TURN_L, OA_TURN_MS);
      } else if (oaRight > OA_MIN_CLEAR) {
        outln("OA:TURN_RIGHT");
        oaStep(OA_TURN_R, OA_TURN_MS);
      } else {
        outln("OA:BLOCKED");
        oaStep(OA_ESC_BACK, OA_ESCAPE_BACK_MS);
      }
      return;

    case OA_TURN_L:
      if (!due) { go(-spd, spd); return; }
      oaDone();
      return;

    case OA_TURN_R:
      if (!due) { go(spd, -spd); return; }
      oaDone();
      return;

    case OA_ESC_BACK:
      if (!due) { go(-spd, -spd); return; }
      stp();
      oaStep(OA_ESC_TURN, OA_ESCAPE_TURN_MS);
      return;

    case OA_ESC_TURN:
      if (!due) { go(spd, -spd); return; }
      oaDone();
      return;
  }
}

// ── Follow mode ───────────────────────────────────────────
// Keeps FOLLOW_TARGET cm from whatever is in front: the farther off the gap is,
// the faster it drives to fix it, and inside the deadband it just waits.
#define FOLLOW_TARGET    20   // cm: the gap the car tries to keep
#define FOLLOW_DEADBAND   4   // cm either side of the target where it holds still
#define FOLLOW_KP         6   // extra PWM per cm of error outside the deadband
#define FOLLOW_MIN_PWM   70   // starting PWM just outside the deadband (never below MIN_DRIVE_PWM)
#define FOLLOW_LOST      55   // cm: farther than this there's nothing to follow

void doFollow() {
  int d   = getDistFiltered();
  int err = d - FOLLOW_TARGET;
  const char* st;
  if (d >= FOLLOW_LOST) {
    stp(); st = "LOST";
  } else if (abs(err) <= FOLLOW_DEADBAND) {
    stp(); st = "OK";
  } else {
    int pwm = driveFloor(FOLLOW_MIN_PWM + (abs(err) - FOLLOW_DEADBAND) * FOLLOW_KP);
    if (err > 0) { autoGo( pwm,  pwm); st = "NEAR";  }
    else         { autoGo(-pwm, -pwm); st = "CLOSE"; }
  }
  if (millis()-statMs >= STAT_EVERY) {
    statMs = millis();
    out("FOLLOW:"); out(st); out(","); outln(d);
  }
}

// Called once whenever the mode changes, so each mode starts from a clean slate.
void enterMode() {
  sonarReset = true;
  lineSeen   = false;
  lineLostMs = 0;
  lineEverSeen = false;
  lineSide   = 0;
  linePos    = 0;
  lineCtlMs  = millis();
  oaState    = OA_DRIVE;
  // Obstacle mode looks straight ahead while it drives: centre the head and wait
  // for it to get there, so no reading is taken while it's still swinging.
  if (mode == M_OBSTACLE) {
    sAngle = 90; radar.write(90);
    oaStep(OA_CENTER, OA_CENTER_MS);
  }
}

// ═════════════════════════════════════════════════════════
//  TABLE EDGE — reads the floor sensors every EDGE_EVERY_MS, never blocks
// ═════════════════════════════════════════════════════════
bool drivingMode() {
  return mode == M_MANUAL || mode == M_OBSTACLE || mode == M_LINE ||
         mode == M_FOLLOW || mode == M_COP;
}

void edgeClear() {
  bool was = edgeBlocked;
  edgeBlocked = false; edgeBacking = false; edgeFloorRun = false; edgeHits = 0;
  if (was) outln("EDGE:CLEAR");
}

void handleEdge() {
  unsigned long now = millis();
  bool rawWanted = mode == M_MANUAL || mode == M_STANDBY;
  if (!edgeOn || !drivingMode()) edgeClear();
  if (!(edgeOn && drivingMode()) && !rawWanted) return;
  if (now - edgeMs < EDGE_EVERY_MS) return;
  edgeMs = now;

  edgeRaw[0] = analogRead(LS);
  edgeRaw[1] = analogRead(MS);
  edgeRaw[2] = analogRead(RS);

  // Calibration help: raw floor readings, twice a second, only when parked or driven by hand.
  if (rawWanted && now - edgeRawMs >= EDGE_RAW_EVERY) {
    edgeRawMs = now;
    out("EDGE_RAW:"); out(edgeRaw[0]); out(","); out(edgeRaw[1]); out(","); outln(edgeRaw[2]);
  }
  if (!edgeOn || !drivingMode()) return;

  bool l = edgeRaw[0] < edgeLow, m = edgeRaw[1] < edgeLow, r = edgeRaw[2] < edgeLow;
  if (l || m || r) {
    edgeL = l; edgeM = m; edgeR = r;
    edgeFloorRun = false;
    if (edgeHits < EDGE_CONFIRM) edgeHits++;
    if (edgeBlocked || edgeHits < EDGE_CONFIRM) return;

    edgeBlocked = true;
    out("EDGE:DETECTED,"); out(edgeRaw[0]); out(","); out(edgeRaw[1]); out(","); outln(edgeRaw[2]);
    if (motorL + motorR > 0) {
      // Heading over it: stop now, then back off (loop() runs the back-off).
      stopMotors();
      manCmd = 'S';   // a held forward has to be pressed again once it's clear
      edgeBacking = true;
      edgeBackMs  = now;
    }
  } else {
    edgeHits = 0;
    if (!edgeBlocked) return;
    if (!edgeFloorRun) { edgeFloorRun = true; edgeFloorMs = now; }
    if (now - edgeFloorMs >= EDGE_CLEAR_MS && !edgeBacking) edgeClear();
  }
}

// Runs in place of the mode's own driving while backing away from an edge.
// stp() (a STOP, a mode change, a lost heartbeat) cancels it at once.
void edgeBackStep() {
  if (millis() - edgeBackMs < EDGE_BACK_MS) {
    go(-EDGE_BACK_PWM, -EDGE_BACK_PWM);
    return;
  }
  stopMotors();
  edgeBacking = false;
  if (mode == M_OBSTACLE) oaEdgeTurn();   // let obstacle mode turn away from it
}

// ═════════════════════════════════════════════════════════
//  COMMAND HANDLER — reads from TCP client when connected, USB Serial when not
// ═════════════════════════════════════════════════════════
String sbuf = "";

void processChar(char c) {
  if (c == '\r') return;
  if (c == '\n') { sbuf = ""; return; }
  sbuf += c;

  // Letter + 3 digits: W090 = aim servo, V180 = speed,
  // O025 = obstacle distance (cm), T350 = line threshold, M017 = play sound,
  // E060 = table-edge threshold (E000 = edge protection off)
  char head = sbuf[0];
  bool isParam = head == 'W' || head == 'V' || head == 'O' || head == 'T' || head == 'M' || head == 'E';
  if (isParam && sbuf.length() == 4) {
    int v = sbuf.substring(1).toInt();
    switch (head) {
      case 'W':
        // Ignored while self-driving: turning the head would blind the sonar, and
        // re-centring it blocks for 300 ms with the motors running.
        if (mode == M_OBSTACLE || mode == M_LINE || mode == M_FOLLOW) break;
        v = constrain(v, 0, 180);
        sAngle = v; radar.write(v);
        sHold = true; sHoldEnd = millis() + 800;
        break;
      case 'V':
        spd = constrain(v, 80, 255);
        out("SPD:"); outln(spd);
        break;
      case 'O':
        obstacleDist = constrain(v, 10, 100);
        break;
      case 'T':
        lineThresh = constrain(v, 0, 999);
        break;
      case 'E':
        if (v <= 0) {
          edgeOn = false;
          edgeClear();
          outln("EDGE:OFF");
        } else {
          edgeLow = constrain(v, 1, 999);
          edgeOn  = true;
          out("EDGE:THRESH,"); outln(edgeLow);
        }
        break;
      case 'M':
        sbuf = "";
        playSound(v);
        return;
    }
    sbuf = ""; return;
  }
  if (sbuf.length() != 1) return;
  if (isParam) return;

  switch (c) {
    case 'P': hbActive = true; hbLastMs = millis(); appClient = true; break;
    case 'H': playHorn(); outln("SOUND:HORN"); break;
    case 'J': playTune(); outln("SOUND:TUNE"); break;
    case '0': setMode(M_STANDBY);  copLocked=false; stp(); outln("MODE:STANDBY");  break;
    case '1': setMode(M_MANUAL);   copLocked=false; stp(); outln("MODE:MANUAL");   break;
    case '2': setMode(M_OBSTACLE); copLocked=false; stp(); outln("MODE:OBSTACLE"); break;
    case '3': setMode(M_LINE);     copLocked=false; stp(); outln("MODE:LINE");     break;
    case '4': setMode(M_RADAR);    copLocked=false; stp(); outln("MODE:RADAR");    break;
    case '5': setMode(M_FOLLOW);   copLocked=false; stp(); outln("MODE:FOLLOW");   break;
    case '6': setMode(M_FASTSCAN); copLocked=false; stp(); outln("MODE:FASTSCAN"); break;
    case '7': setMode(M_COP);      copLocked=false; stp(); outln("MODE:COP");      break;
    case 'F': case 'B': case 'L': case 'R': case 'S':
      manCmd = c;
      if (c == 'S') edgeBacking = false;   // STOP also cuts an edge back-off short
      break;
    case '+': spd=min(255,spd+20); out("SPD:"); outln(spd); break;
    case '-': spd=max(80, spd-20); out("SPD:"); outln(spd); break;
    case 'G':
      guardOn = !guardOn;
      guardWarn = false;
      outln(guardOn ? "PROX:ON" : "PROX:OFF");
      break;
    case 'K':
      copLocked = !copLocked;
      if (copLocked) {
        copLockAngle = sAngle;
        radar.write(copLockAngle);
        out("COP:LOCKED,"); outln(copLockAngle);
      } else {
        outln("COP:SCANNING");
      }
      break;
    default: break;
  }
  sbuf = "";
}

// Who the current client is, noted when it connects, so a reconnect from the
// same controller on a new port is told apart from the client we already have.
IPAddress     linkIP;
uint16_t      linkPort = 0;

// Let a new connection replace a half-open one. Kept OFF: tested 2026-11-10, calling
// tcpServer.accept() while a client is linked made the watchdog reset the board about
// 8 s after every connect. With it off, a half-open link still blocks reconnects until
// it times out.
#define LINK_TAKEOVER 0

void adoptClient(WiFiClient& c, unsigned long now) {
  dataClient = c;
  linkUp = true;
  linkCheckMs = now;
  hbActive = false;
  appClient = false;
  linkIP   = dataClient.remoteIP();
  linkPort = dataClient.remotePort();
  Serial.println("[wifi] Flask connected via TCP");
  outln("READY:EraX Robot");
  out("MODE:"); outln(MODE_NAMES[mode]);
}

void handleCommands() {
  unsigned long now = millis();

  // Accept new TCP connection from Flask
  if (!linkUp) {
    WiFiClient c = tcpServer.available();
    if (c) adoptClient(c, now);
  } else if (now - linkCheckMs >= LINK_CHECK_MS) {
    linkCheckMs = now;
    if (!dataClient.connected()) {
      linkUp = false;
      dataClient.stop();
    } else if (LINK_TAKEOVER) {
      // A controller that vanished without closing (changed IP, left Wi-Fi) leaves
      // a half-open link that could take minutes to time out, and the car would
      // refuse it when it comes back. So a NEW connection takes over from the old
      // one. accept() only hands back newly accepted sockets (available() can return
      // the current client when it has data), and it's checked against the current
      // client anyway so that one is never replaced by itself.
      WiFiClient c = tcpServer.accept();
      if (c && !(c == dataClient && c.remotePort() == linkPort && c.remoteIP() == linkIP)) {
        stp();   // the controller changed: don't keep driving on the old one's command
        Serial.println("[wifi] new client while linked, replacing the old connection");
        dataClient.stop();
        adoptClient(c, now);
      }
    }
  }

  // Read commands from TCP client (preferred) or USB Serial (fallback)
  if (linkUp) {
    uint8_t in[64];
    int n = dataClient.available();
    while (n > 0) {
      int got = dataClient.read(in, min(n, (int)sizeof(in)));
      if (got <= 0) break;
      for (int i = 0; i < got; i++) processChar((char)in[i]);
      n -= got;
    }
  } else {
    while (Serial.available()) {
      processChar((char)Serial.read());
    }
  }
}

// ═════════════════════════════════════════════════════════
//  PHONE APP LINK — stop if the app goes quiet, report state
//  Runs after handleCommands so pings that queued up during a
//  blocking manoeuvre are counted before the timeout is checked.
// ═════════════════════════════════════════════════════════
void handleAppLink() {
  unsigned long now = millis();

  // The app has gone quiet for good (left Wi-Fi, closed, phone locked): free the
  // single client slot so it can connect again. Only apps send P, so the web panel
  // and keyboard_control.py are never cut off by this.
  if (appClient && linkUp && now - hbLastMs > HB_DROP_MS) {
    Serial.println("[link] app silent, closing its connection");
    dataClient.stop();
    linkUp = false;
    appClient = false;
    hbActive = false;
    return;
  }

  if (!hbActive) return;

  if (now - hbLastMs > HB_TIMEOUT) {
    hbActive = false;
    stp();
    outln("SAFE:LINK_LOST");
    // Debug detail, USB only: was it the Wi-Fi, or did this board stall?
    Serial.print("[link] no heartbeat for "); Serial.print(now - hbLastMs);
    Serial.print(" ms, slowest loop "); Serial.print(slowestLoopMs); Serial.println(" ms");
    // Manual driving just stops, so the phone can carry on after it reconnects.
    // Self-driving modes go to Standby: they shouldn't run on with nobody watching.
    if (mode != M_MANUAL) {
      setMode(M_STANDBY);
      copLocked = false;
      outln("MODE:STANDBY");
    }
    // Keep the connection open: weak Wi-Fi often stalls for a second and then
    // recovers. The next P turns telemetry back on, and a held drive button
    // (the app sends it with every P) gets the car moving again.
    return;
  }

  if (now - rssiMs >= RSSI_EVERY) {
    rssiMs = now;
    rssi = WiFi.RSSI();
  }

  if (now - telMs < TEL_EVERY) return;
  telMs = now;
  if (slowestLoopMs > 150) { Serial.print("[loop] slow: "); Serial.print(slowestLoopMs); Serial.println(" ms"); }
  slowestLoopMs = 0;
  // TEL:mode,speed,motorL,motorR,lineL,lineM,lineR,lineThresh,obstacleDist,rssi,uptimeSec,guard
  out("TEL:");  out(mode);
  out(",");     out(spd);
  out(",");     out(motorL);
  out(",");     out(motorR);
  out(",");     out(analogRead(LS));
  out(",");     out(analogRead(MS));
  out(",");     out(analogRead(RS));
  out(",");     out(lineThresh);
  out(",");     out(obstacleDist);
  out(",");     out(rssi);
  out(",");     out((int)(now / 1000));
  out(",");     outln(guardOn ? 1 : 0);
}

// ═════════════════════════════════════════════════════════
//  IR REMOTE
// ═════════════════════════════════════════════════════════
void handleIR() {
  if (!IrReceiver.decode()) return;
  uint32_t v = IrReceiver.decodedIRData.decodedRawData;
  if (v==16738455||v==3238126971) { setMode(M_LINE);     stp(); outln("MODE:LINE");     }
  if (v==16750695||v==2538093563) { setMode(M_OBSTACLE); stp(); outln("MODE:OBSTACLE"); }
  if (v==16756815||v==4039382595) { setMode(M_FOLLOW);   stp(); outln("MODE:FOLLOW");   }
  if (v==16724175||v==2534850111) { setMode(M_MANUAL);   stp(); outln("MODE:MANUAL");   }
  if (v==16736925||v==5316027)    { setMode(M_MANUAL); manCmd='F'; }
  if (v==16754775||v==2747854299) { setMode(M_MANUAL); manCmd='B'; }
  if (v==16720605||v==1386468383) { setMode(M_MANUAL); manCmd='L'; }
  if (v==16761405||v==553536955)  { setMode(M_MANUAL); manCmd='R'; }
  if (v==16712445||v==3622325019) { setMode(M_STANDBY);  stp(); outln("MODE:STANDBY");  }
  IrReceiver.resume();
}

// ═════════════════════════════════════════════════════════
//  PROXIMITY GUARD
// ═════════════════════════════════════════════════════════
void handleGuard() {
  if (!guardOn) { guardBlocked = false; return; }
  unsigned long now = millis();
  bool forward = motorL > 0 && motorR > 0;

  if (now - guardMs >= GUARD_EVERY) {
    guardMs = now;
    guardDist = getDist();

    if (guardDist < GUARD_BLOCK) {
      if (forward) stopMotors();   // self-driving modes push forward again every loop
      if (!guardBlocked) {
        guardBlocked = true;
        out("PROX:BLOCKED,"); outln(guardDist);
        guardBeepMs = 0;   // beep straight away
      }
      guardWarn = true;
    } else {
      guardBlocked = false;
      if (guardDist < GUARD_WARN) {
        out("PROX:ALERT,"); outln(guardDist);
        guardWarn = true;
      } else if (guardWarn) {
        outln("PROX:CLEAR");
        guardWarn = false;
      }
    }
  }

  // The beeping keeps going until it's safe again, moving or not.
  if (guardBlocked) {
    // Too close: a low warning beep, over and over.
    if (millis() - guardBeepMs >= 450) {
      motorNote(440, 140);
      guardBeepMs = millis();
    }
  } else if (guardWarn && guardDist < GUARD_WARN) {
    // Getting close: parking-sensor beeps, faster as it gets closer.
    unsigned long gap = map(guardDist, GUARD_BLOCK, GUARD_WARN, 120, 700);
    if (millis() - guardBeepMs >= gap) {
      motorNote(1300, 35);
      guardBeepMs = millis();
    }
  }
}

// Forward was pressed while the guard is blocking: refuse (handleGuard is already beeping).
void guardRefuseForward() {
  stopMotors();
}

// ═════════════════════════════════════════════════════════
//  WIFI SETUP — scans for hotspot, handles Unicode apostrophe in iPhone name
// ═════════════════════════════════════════════════════════
void connectWiFi() {
  const char* candidates[] = { WIFI_SSID_1, WIFI_SSID_2, nullptr };

  // Step-by-step diagnostic
  Serial.println("[wifi] Step 1: calling WiFi.status()"); Serial.flush();
  int st = WiFi.status();
  Serial.print("[wifi] Step 2: status="); Serial.println(st); Serial.flush();

  if (st == WL_NO_MODULE) {
    Serial.println("[wifi] ERROR: WiFi module not found!"); Serial.flush();
    return;
  }
  Serial.println("[wifi] Step 3: module ok, calling WiFi.begin()"); Serial.flush();

  WiFi.begin(candidates[0], WIFI_PASS);
  Serial.println("[wifi] Step 4: begin() returned"); Serial.flush();

  unsigned long t0 = millis();
  while (WiFi.status() != WL_CONNECTED && millis() - t0 < 20000) {
    delay(500); WDT.refresh(); Serial.print("."); Serial.flush();
  }
  Serial.println();
  if (WiFi.status() == WL_CONNECTED) { return; }
  Serial.println("[wifi] SSID 0 failed, trying SSID 1"); Serial.flush();
  WiFi.begin(candidates[1], WIFI_PASS);

  int ci = 1;  // candidate index
  while (WiFi.status() != WL_CONNECTED) {
    const char* ssid = candidates[ci];
    if (!ssid) { ci = 0; ssid = candidates[0]; delay(3000); }

    Serial.print("[wifi] Trying: "); Serial.println(ssid); Serial.flush();
    WiFi.begin(ssid, WIFI_PASS);

    unsigned long t = millis();
    while (WiFi.status() != WL_CONNECTED && millis() - t < 15000) {
      delay(500); WDT.refresh(); Serial.print(".");
    }
    Serial.println();

    if (WiFi.status() == WL_CONNECTED) break;
    Serial.println("  -> failed, next...");
    ci++;
  }

  Serial.println();
  Serial.println("════════════════════════════════════════");
  Serial.print  ("  IP address : "); Serial.println(WiFi.localIP());
  Serial.print  ("  TCP port   : "); Serial.println(TCP_PORT);
  Serial.println("  Update server.py: R4_IP = \"" + WiFi.localIP().toString() + "\"");
  Serial.println("════════════════════════════════════════");
}

// ═════════════════════════════════════════════════════════
//  SETUP
// ═════════════════════════════════════════════════════════
void setup() {
  pinMode(PWMA, OUTPUT); pinMode(PWMB, OUTPUT);
  pinMode(STBY, OUTPUT);
  pinMode(AINP, OUTPUT); pinMode(BINP, OUTPUT);
  pinMode(TRIG, OUTPUT); pinMode(ECHO, INPUT);
  pinMode(LS, INPUT); pinMode(MS, INPUT); pinMode(RS, INPUT);

  Serial.begin(115200);
  delay(2000);
  Serial.println("\n[boot] EraX Robot Car R4 WiFi starting...");

  // Connect to WiFi FIRST — before IR/Servo interrupts that disturb SPI
  connectWiFi();

  IrReceiver.begin(IR_PIN);
  stp();

  // Boot sweep
  radar.attach(SERVO_PIN);
  radar.write(0);   delay(500);
  radar.write(180); delay(800);
  radar.write(90);  delay(500);

  // Start TCP server
  tcpServer.begin();
  Serial.println("[tcp] Server listening on port " + String(TCP_PORT));
  Serial.println("[boot] Ready — waiting for Flask connection");

  // Watchdog: if the loop ever freezes for 5 s (it has, waiting on a Wi-Fi chip
  // that stopped answering), the board restarts itself and is back in seconds.
  WDT.begin(5000);
}

// ═════════════════════════════════════════════════════════
//  LOOP
// ═════════════════════════════════════════════════════════
void loop() {
  WDT.refresh();
  unsigned long loopNow = millis();
  if (loopStartMs) slowestLoopMs = max(slowestLoopMs, loopNow - loopStartMs);
  loopStartMs = loopNow;
  handleCommands();
  handleAppLink();
  handleIR();
  handleGuard();
  handleEdge();

  // WiFi watchdog (WiFi.status() is a round trip to the Wi-Fi chip, so not every loop)
  static unsigned long wifiCheckMs = 0;
  if (millis() - wifiCheckMs >= 2000) {
    wifiCheckMs = millis();
    if (WiFi.status() != WL_CONNECTED) {
      Serial.println("[wifi] Reconnecting...");
      stp();
      linkUp = false;
      connectWiFi();
    }
  }

  // A mode change from anywhere (app, IR, heartbeat loss) restarts the mode's state.
  if (modeDirty) { modeDirty = false; enterMode(); }

  switch (mode) {
    case M_RADAR:
      radarStep();
      break;

    case M_COP:
      if (!copLocked) {
        radarStep();
      } else {
        if (millis() - copStatMs >= COP_STAT_EVERY) {
          copStatMs = millis();
          int d = getDist();
          out(copLockAngle); out(","); outln(d);
          if (d > 150) {
            copLocked = false;
            outln("COP:LOST");
          } else if (d < 15) {
            out("COP:CLOSE,"); outln(d);
          } else if (d < 40) {
            out("COP:OK,"); outln(d);
          } else {
            out("COP:NEAR,"); outln(d);
          }
        }
      }
      break;

    case M_FASTSCAN:
      fastScanStep();
      break;

    case M_MANUAL:
      if (millis() - sLastMs >= IDLE_DIST_MS) {
        sLastMs = millis();
        out(sAngle); out(","); outln(getDist());
      }
      break;

    case M_OBSTACLE:
      // While it stops to look around, the scan sends its own angle,dist lines.
      if (oaState == OA_DRIVE && millis() - sLastMs >= IDLE_DIST_MS) {
        sLastMs = millis();
        out(sAngle); out(","); outln(getDist());
      }
      break;

    case M_LINE:
    case M_FOLLOW:
    case M_STANDBY:
    default:
      if (sAngle != 90) { sAngle = 90; radar.write(90); delay(300); }
      if (millis() - sLastMs >= IDLE_DIST_MS) {
        sLastMs = millis();
        out("90,"); outln(getDist());
      }
      break;
  }

  // Backing away from a table edge takes over the motors until it's done.
  if (edgeBacking) { edgeBackStep(); return; }

  switch (mode) {
    case M_STANDBY:
    case M_RADAR:    stp();        break;
    case M_MANUAL:
    case M_COP:
      switch (manCmd) {
        case 'F':
          if (guardBlocked) guardRefuseForward();
          else if (edgeBlocked) stopMotors();   // table edge: forward refused, back and spin still work
          else fwd();
          break;
        case 'B': bwd(); break;
        case 'L': lft(); break;
        case 'R': rgt(); break;
        default:  stp(); break;
      }
      break;
    case M_OBSTACLE:  doObstacle(); break;
    case M_FASTSCAN:  stp();        break;
    case M_LINE:      doLine();     break;
    case M_FOLLOW:    doFollow();   break;
  }
}
