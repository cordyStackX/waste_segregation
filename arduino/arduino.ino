/*
  BinThere three-bin lid controller (three SG90 servo motors)

  Serial, 9600 baud, one command per line:

    PING                 -> PONG
    OPEN:BIO             -> open biodegradable lid; OK:OPEN:BIO
    OPEN:NONBIO          -> open non-biodegradable lid; OK:OPEN:NONBIO
    OPEN:RESIDUAL        -> open residual/special-waste lid; OK:OPEN:RESIDUAL
    CLOSE:BIO/NONBIO/RESIDUAL -> close that lid; OK:CLOSE:<BIN>
    CLOSE:ALL or OFF     -> close all lids; OK:CLOSE:ALL

  Wiring:
    BIO SG90 signal (orange/yellow)      -> D9
    NONBIO SG90 signal (orange/yellow)   -> D10
    RESIDUAL SG90 signal (orange/yellow)-> D11
    Servo red wires                      -> regulated external 5 V supply
    Servo brown/black wires              -> supply GND and Arduino GND

  Do not power three servos from the Arduino Uno 5 V pin. Use a regulated
  supply rated for the combined stall current. Adjust the per-bin angle values
  and pulse limits below to match the lid linkages and servo.
*/

#include <Servo.h>
#include <string.h>

const uint8_t SERVO_PINS[] = {9, 10, 11};
const char *BIN_CODES[] = {"BIO", "NONBIO", "RESIDUAL"};
const uint8_t BIN_COUNT = sizeof(SERVO_PINS) / sizeof(SERVO_PINS[0]);

const int16_t SERVO_MIN_ANGLE = -10;
const int16_t SERVO_MAX_ANGLE = 180;
const uint16_t SERVO_MIN_PULSE_US = 500;
const uint16_t SERVO_ZERO_PULSE_US = 544;
const uint16_t SERVO_MAX_PULSE_US = 2400;

// Angle order matches SERVO_PINS / BIN_CODES: BIO, NONBIO, RESIDUAL.
// These are starting values; tune them to the mechanical linkage if needed.
// A negative closed angle is mapped to a pulse below the configured zero pulse.
const int16_t SERVO_CLOSED_ANGLES[] = {-10, -10, -10};
const int16_t SERVO_OPEN_ANGLES[] = {90, 90, 90};
char buf[40];
uint8_t len = 0;
Servo lids[BIN_COUNT];

int binIndex(const char *code) {
  for (uint8_t i = 0; i < BIN_COUNT; i++) {
    if (strcmp(code, BIN_CODES[i]) == 0) return i;
  }
  return -1;
}

bool setLidAngle(uint8_t index, int16_t angle) {
  if (angle < SERVO_MIN_ANGLE || angle > SERVO_MAX_ANGLE) return false;
  const long pulseWidth = angle < 0
      ? map(angle, SERVO_MIN_ANGLE, 0, SERVO_MIN_PULSE_US, SERVO_ZERO_PULSE_US)
      : map(angle, 0, SERVO_MAX_ANGLE, SERVO_ZERO_PULSE_US, SERVO_MAX_PULSE_US);
  lids[index].writeMicroseconds(pulseWidth);
  return true;
}

bool closeLid(uint8_t index) {
  return setLidAngle(index, SERVO_CLOSED_ANGLES[index]);
}

bool openLid(uint8_t index) {
  return setLidAngle(index, SERVO_OPEN_ANGLES[index]);
}

void closeAllLids() {
  for (uint8_t i = 0; i < BIN_COUNT; i++) {
    if (SERVO_CLOSED_ANGLES[i] < SERVO_MIN_ANGLE ||
        SERVO_CLOSED_ANGLES[i] > SERVO_MAX_ANGLE) {
      Serial.println("ERR:BAD_ANGLE");
      return;
    }
  }
  for (uint8_t i = 0; i < BIN_COUNT; i++) closeLid(i);
  Serial.println("OK:CLOSE:ALL");
}

void handleCommand(const char *cmd) {
  if (strcmp(cmd, "PING") == 0) {
    Serial.println("PONG");
  } else if (strcmp(cmd, "OFF") == 0 || strcmp(cmd, "CLOSE:ALL") == 0) {
    closeAllLids();
  } else if (strncmp(cmd, "OPEN:", 5) == 0) {
    int index = binIndex(cmd + 5);
    if (index < 0) {
      Serial.println("ERR:BAD_BIN");
      return;
    }
    if (!openLid((uint8_t)index)) {
      Serial.println("ERR:BAD_ANGLE");
      return;
    }
    Serial.print("OK:OPEN:");
    Serial.println(BIN_CODES[index]);
  } else if (strncmp(cmd, "CLOSE:", 6) == 0) {
    int index = binIndex(cmd + 6);
    if (index < 0) {
      Serial.println("ERR:BAD_BIN");
      return;
    }
    if (!closeLid((uint8_t)index)) {
      Serial.println("ERR:BAD_ANGLE");
      return;
    }
    Serial.print("OK:CLOSE:");
    Serial.println(BIN_CODES[index]);
  } else {
    Serial.println("ERR:BAD_CMD");
  }
}

void setup() {
  Serial.begin(9600);
  for (uint8_t i = 0; i < BIN_COUNT; i++) {
    lids[i].attach(SERVO_PINS[i], SERVO_MIN_PULSE_US, SERVO_MAX_PULSE_US);
    if (!closeLid(i)) Serial.println("ERR:BAD_ANGLE_CONFIG");
  }
  Serial.println("READY");
}

void loop() {
  while (Serial.available()) {
    char c = Serial.read();
    if (c == '\n' || c == '\r') {
      if (len > 0) {
        buf[len] = '\0';
        handleCommand(buf);
        len = 0;
      }
    } else if (len < sizeof(buf) - 1) {
      buf[len++] = c;
    } else {
      len = 0;
      Serial.println("ERR:TOO_LONG");
    }
  }
}
