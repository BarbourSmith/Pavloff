// =====================================================================
// WiFi debug mode
// ---------------------------------------------------------------------
// Included from main.cpp (shares its globals). When enabled, the device:
//   * stays awake (no idle deep sleep) and keeps BLE running, so the app
//     keeps working while you watch what the sensor sees
//   * joins the WiFi network stored in NVS (or, if none / it fails,
//     opens its own AP "Pavloff-Debug")
//   * advertises itself as pavloff.local (mDNS)
//   * streams every processed sample (~90 Hz) as CSV on TCP port 3333
//   * accepts text commands on that same TCP socket, on USB serial, and
//     over HTTP GET /cmd?c=...  (see "help")
//
// Line protocol on the stream (and on USB serial when "stream on"):
//   H,<column names>     header, sent on connect
//   C,key=value,...      current detection config
//   D,<values>           one sample per loop iteration
//   E,<t_ms>,<EVENT>,... events (REP, STATE, CAL_START, CAL_DONE, ...)
//   # ...                human readable replies / log
//
// Enable with:  serial/TCP "debug on", or BLE write "DEBUG" to the rep
// characteristic. Disable with "debug off" (both reboot the device).
// =====================================================================

#include <lwip/sockets.h>
#include <errno.h>

#define DEBUG_AP_SSID "Pavloff-Debug"
#define DEBUG_AP_PASSWORD "pavloff123"
#define DEBUG_STREAM_PORT 3333
#define DEBUG_HOSTNAME "pavloff"
#define DEBUG_STA_TIMEOUT_MS 15000
#define DEBUG_FLUSH_INTERVAL_MS 40

bool wifiDebugMode = false;          // Persisted in NVS ("settings"/"wifiDebug")
bool debugSerialStream = false;      // Runtime only: mirror the stream to USB serial
bool debugStaConnected = false;
bool debugApActive = false;
WebServer* debugHttp = nullptr;
WiFiServer* debugTcp = nullptr;
WiFiClient debugClient;
String debugClientLine;
String debugSerialLine;
char debugTxBuf[4096];
size_t debugTxLen = 0;
unsigned long debugLastFlush = 0;
unsigned long debugDroppedLines = 0;
unsigned long debugSampleIndex = 0;

static const char DEBUG_CSV_HEADER[] =
  "H,t_ms,dt_ms,ax,ay,az,gx,gy,gz,"
  "fax,fay,faz,linX,linY,linZ,velX,velY,velZ,"
  "linMag,gyroMag,rawMagDev,stationary,moving,repState,repCount,durActive\n";

// Values captured by loop() for the current sample
struct DebugSample {
  unsigned long t;
  float dtMs;
  int16_t ax, ay, az, gx, gy, gz;   // raw MPU6050 counts
  float fax, fay, faz;              // offset-corrected, low-pass filtered accel (g)
  float linX, linY, linZ;           // earth-frame linear accel (m/s^2), after stationary zeroing
  float velX, velY, velZ;           // damped velocity (m/s)
  float linMag;                     // linear accel magnitude (g) — what detectRep sees
  float gyroMag;                    // rad/s
  float rawMagDev;                  // |raw accel magnitude - 1g|
  bool stationary;
  bool moving;                      // detectRep's isMoving
  bool valid;                       // false on the first iteration (no integration)
};
DebugSample dbg;

// Print that captures into a String (used for HTTP replies)
class StringPrint : public Print {
 public:
  String s;
  size_t write(uint8_t c) override { s += (char)c; return 1; }
};

bool debugStreaming() {
  return (debugClient && debugClient.connected()) || debugSerialStream;
}

unsigned long debugMaxLoopMs = 0;     // Longest loop iteration seen (reset by "status")
unsigned long debugSentBytes = 0;

// Non-blocking send. WiFiClient::write() can block for seconds when the TCP
// send buffer is full (WiFi must use modem sleep while BLE is on), which would
// stall the sensing loop and corrupt dt. Instead send what the socket accepts
// right now, keep the rest, and drop new lines if the buffer fills up.
void debugFlush() {
  debugLastFlush = millis();
  if (debugTxLen == 0) return;
  if (!(debugClient && debugClient.connected())) { debugTxLen = 0; return; }
  int fd = debugClient.fd();
  if (fd < 0) { debugTxLen = 0; return; }
  ssize_t sent = send(fd, debugTxBuf, debugTxLen, MSG_DONTWAIT);
  if (sent > 0) {
    debugSentBytes += sent;
    if ((size_t)sent < debugTxLen) memmove(debugTxBuf, debugTxBuf + sent, debugTxLen - sent);
    debugTxLen -= sent;
  } else if (sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
    debugClient.stop();
    debugTxLen = 0;
  }
}

// Queue one complete line (must end in '\n') to all active sinks
void debugSendLine(const char* line, size_t len) {
  if (debugSerialStream) {
    Serial.write((const uint8_t*)line, len);
  }
  if (debugClient && debugClient.connected()) {
    if (debugTxLen + len > sizeof(debugTxBuf)) debugFlush();
    if (len <= sizeof(debugTxBuf) - debugTxLen) {  // otherwise socket is backed up: drop
      memcpy(debugTxBuf + debugTxLen, line, len);
      debugTxLen += len;
    } else {
      debugDroppedLines++;
    }
  }
}

// Emit an event line: E,<t>,<NAME>[,details]
void debugEvent(const char* name, const char* details) {
  if (!wifiDebugMode && !debugSerialStream) return;
  char line[160];
  int n = snprintf(line, sizeof(line), "E,%lu,%s%s%s\n", millis(), name,
                   (details && details[0]) ? "," : "", details ? details : "");
  if (n > 0) debugSendLine(line, min((size_t)n, sizeof(line) - 1));
}

const char* repStateName(RepState s) {
  switch (s) {
    case REP_IDLE: return "IDLE";
    case REP_MOVING_UP: return "UP";
    case REP_MOVING_DOWN: return "DOWN";
    case REP_TRANSITION: return "TRANS";
  }
  return "UNKNOWN";
}

void debugPrintConfig(Print& out) {
  out.printf("C,fw=%s,repAccel=%.3f,repVel=%.3f,vib=%.3f,stillAccel=%.3f,stillGyro=%.3f,"
             "velDamp=%.4f,minPhase=%lu,restTimeout=%d,accelAlpha=%.2f,"
             "accelOff=%.4f/%.4f/%.4f,gyroOff=%.3f/%.3f/%.3f,wakeOnMove=%d\n",
             FIRMWARE_VERSION, repAccelThreshold, repVelocityThreshold, vibrationAccelThreshold,
             stationaryAccelThreshold, stationaryGyroThreshold, velocityDamping, repMinPhaseMs,
             REP_REST_TIMEOUT_MS, ACCEL_FILTER_ALPHA,
             accelXoffset, accelYoffset, accelZoffset, gyroXoffset, gyroYoffset, gyroZoffset,
             wakeOnMovement ? 1 : 0);
}

void debugBroadcastConfig() {
  StringPrint sp;
  debugPrintConfig(sp);
  debugSendLine(sp.s.c_str(), sp.s.length());
}

// Called once per loop iteration from loop()
void debugEmitSample() {
  if (!debugStreaming()) return;
  if (!dbg.valid) return;
  if ((unsigned long)dbg.dtMs > debugMaxLoopMs) debugMaxLoopMs = (unsigned long)dbg.dtMs;
  debugSampleIndex++;
  char line[320];
  int n = snprintf(line, sizeof(line),
    "D,%lu,%.1f,%d,%d,%d,%d,%d,%d,"
    "%.4f,%.4f,%.4f,%.3f,%.3f,%.3f,%.4f,%.4f,%.4f,"
    "%.4f,%.4f,%.4f,%d,%d,%s,%d,%d\n",
    dbg.t, dbg.dtMs, dbg.ax, dbg.ay, dbg.az, dbg.gx, dbg.gy, dbg.gz,
    dbg.fax, dbg.fay, dbg.faz, dbg.linX, dbg.linY, dbg.linZ, dbg.velX, dbg.velY, dbg.velZ,
    dbg.linMag, dbg.gyroMag, dbg.rawMagDev, dbg.stationary ? 1 : 0, dbg.moving ? 1 : 0,
    repStateName(repState), repCount, isActivityActive ? 1 : 0);
  if (n > 0) debugSendLine(line, min((size_t)n, sizeof(line) - 1));
}

void saveWifiDebugMode(bool enabled) {
  preferences.begin("settings", false);
  preferences.putBool("wifiDebug", enabled);
  preferences.end();
}

void loadWifiDebugMode() {
  preferences.begin("settings", true);
  wifiDebugMode = preferences.getBool("wifiDebug", false);
  preferences.end();
  DEBUG_PRINT("WiFi debug mode: ");
  DEBUG_PRINTLN(wifiDebugMode ? "ENABLED" : "disabled");
}

void saveWifiCredentials(const String& ssid, const String& pass) {
  preferences.begin("wifidbg", false);
  preferences.putString("ssid", ssid);
  preferences.putString("pass", pass);
  preferences.end();
}

void loadWifiCredentials(String& ssid, String& pass) {
  preferences.begin("wifidbg", true);
  ssid = preferences.getString("ssid", "");
  pass = preferences.getString("pass", "");
  preferences.end();
}

// WiFi firmware update key. Settable ONLY over USB serial ("otakey <key>"),
// never over the network. /update refuses all uploads until a key is set,
// and requires HTTP basic auth (user "pavloff", password = key).
#define OTA_KEY_MIN_LEN 16
String loadOtaKey() {
  preferences.begin("wifidbg", true);
  String k = preferences.getString("otakey", "");
  preferences.end();
  return k;
}

void saveOtaKey(const String& key) {
  preferences.begin("wifidbg", false);
  preferences.putString("otakey", key);
  preferences.end();
}

void debugPrintStatus(Print& out) {
  String ssid, pass;
  loadWifiCredentials(ssid, pass);
  out.printf("# fw=%s uptime=%lus debugMode=%d serialStream=%d\n", FIRMWARE_VERSION,
             millis() / 1000, wifiDebugMode ? 1 : 0, debugSerialStream ? 1 : 0);
  if (debugStaConnected) {
    out.printf("# wifi=STA ssid=%s ip=%s rssi=%d host=%s.local port=%d\n", WiFi.SSID().c_str(),
               WiFi.localIP().toString().c_str(), WiFi.RSSI(), DEBUG_HOSTNAME, DEBUG_STREAM_PORT);
  } else if (debugApActive) {
    out.printf("# wifi=AP ssid=%s ip=%s port=%d (saved ssid: '%s')\n", DEBUG_AP_SSID,
               WiFi.softAPIP().toString().c_str(), DEBUG_STREAM_PORT, ssid.c_str());
  } else {
    out.printf("# wifi=off (saved ssid: '%s')\n", ssid.c_str());
  }
  out.printf("# ble=%s reps=%d state=%s durActive=%d battery=%.2fV heap=%u\n",
             deviceConnected ? "connected" : "advertising", repCount, repStateName(repState),
             isActivityActive ? 1 : 0, batteryVoltage, ESP.getFreeHeap());
  out.printf("# stream: sentBytes=%lu droppedLines=%lu maxLoopMs=%lu (since last status)\n",
             debugSentBytes, debugDroppedLines, debugMaxLoopMs);
  debugMaxLoopMs = 0;
  out.printf("# wifiUpdate=%s\n", loadOtaKey().length() ? "enabled (key set)" : "disabled (no key; set over USB)");
  debugPrintConfig(out);
}

void debugPrintHelp(Print& out) {
  out.print(
    "# Commands:\n"
    "#   help | status | config\n"
    "#   debug on|off            enable/disable WiFi debug mode (reboots)\n"
    "#   wifi <ssid>|<password>  save WiFi network for debug mode (reboots if in debug mode)\n"
    "#   wifi clear              forget saved network (falls back to AP " DEBUG_AP_SSID ")\n"
    "#   stream on|off           mirror the sample stream to USB serial\n"
    "#   set <name> <value>      live-tune (not saved): repAccel repVel vib stillAccel\n"
    "#                           stillGyro velDamp minPhase\n"
    "#   reset                   reset rep count / duration\n"
    "#   cal                     run calibration (keep flat & still)\n"
    "#   acceloff <x> <y> <z>    set + save accel offsets (g)\n"
    "#   mark [text]             drop an E,MARK event into the stream\n"
    "#   reboot\n"
    "#   otakey <key>|clear      (USB serial only) set/clear WiFi firmware update key\n");
}

// Parse and execute one command line. Replies go to `out`.
void handleDebugCommand(String line, Print& out) {
  line.trim();
  if (line.length() == 0) return;
  int sp = line.indexOf(' ');
  String cmd = (sp < 0) ? line : line.substring(0, sp);
  String arg = (sp < 0) ? String("") : line.substring(sp + 1);
  cmd.toLowerCase();
  arg.trim();
  lastActivityTime = millis();

  if (cmd == "help" || cmd == "?") {
    debugPrintHelp(out);
  } else if (cmd == "status") {
    debugPrintStatus(out);
  } else if (cmd == "config" || cmd == "get") {
    debugPrintConfig(out);
  } else if (cmd == "debug") {
    bool on = (arg == "on" || arg == "1");
    bool off = (arg == "off" || arg == "0");
    if (!on && !off) { out.println("# usage: debug on|off"); return; }
    saveWifiDebugMode(on);
    out.printf("# WiFi debug mode %s - rebooting\n", on ? "ENABLED" : "DISABLED");
    debugFlush();
    delay(300);
    ESP.restart();
  } else if (cmd == "wifi") {
    if (arg == "clear") {
      saveWifiCredentials("", "");
      out.println("# WiFi credentials cleared");
      return;
    }
    int bar = arg.indexOf('|');
    if (bar <= 0) { out.println("# usage: wifi <ssid>|<password>"); return; }
    saveWifiCredentials(arg.substring(0, bar), arg.substring(bar + 1));
    out.printf("# WiFi credentials saved for '%s'\n", arg.substring(0, bar).c_str());
    if (wifiDebugMode) {
      out.println("# rebooting to connect");
      debugFlush();
      delay(300);
      ESP.restart();
    } else {
      out.println("# now run: debug on");
    }
  } else if (cmd == "stream") {
    debugSerialStream = (arg == "on" || arg == "1");
    out.printf("# serial stream %s\n", debugSerialStream ? "ON" : "OFF");
    if (debugSerialStream) {
      Serial.print(DEBUG_CSV_HEADER);
      debugPrintConfig(Serial);
    }
  } else if (cmd == "set") {
    int sp2 = arg.indexOf(' ');
    if (sp2 < 0) { out.println("# usage: set <name> <value>"); return; }
    String name = arg.substring(0, sp2);
    float v = arg.substring(sp2 + 1).toFloat();
    if (name == "repAccel") repAccelThreshold = v;
    else if (name == "repVel") repVelocityThreshold = v;
    else if (name == "vib") vibrationAccelThreshold = v;
    else if (name == "stillAccel") stationaryAccelThreshold = v;
    else if (name == "stillGyro") stationaryGyroThreshold = v;
    else if (name == "velDamp") velocityDamping = v;
    else if (name == "minPhase") repMinPhaseMs = (unsigned long)v;
    else { out.printf("# unknown setting '%s'\n", name.c_str()); return; }
    out.printf("# %s = %g\n", name.c_str(), v);
    debugBroadcastConfig();
  } else if (cmd == "reset") {
    repCount = 0;
    repState = REP_IDLE;
    phaseStartTime = millis();
    totalDuration = 0;
    isActivityActive = false;
    durationStartTime = millis();
    lastVibrationTime = millis();
    out.println("# reps/duration reset");
    debugEvent("RESET", "");
  } else if (cmd == "cal" || cmd == "calibrate") {
    calibrationRequested = true;
    out.println("# calibration queued - keep device flat and still");
  } else if (cmd == "acceloff") {
    // Set + save accel offsets directly, e.g. to restore known-good values
    float x, y, z;
    if (sscanf(arg.c_str(), "%f %f %f", &x, &y, &z) != 3) { out.println("# usage: acceloff <x> <y> <z>"); return; }
    accelXoffset = x; accelYoffset = y; accelZoffset = z;
    saveCalibrationOffsets(gyroXoffset, gyroYoffset, gyroZoffset, accelXoffset, accelYoffset, accelZoffset);
    out.printf("# accel offsets set and saved: %.4f %.4f %.4f\n", x, y, z);
    debugBroadcastConfig();
  } else if (cmd == "mark") {
    debugEvent("MARK", arg.c_str());
    out.println("# marked");
  } else if (cmd == "reboot") {
    out.println("# rebooting");
    debugFlush();
    delay(300);
    ESP.restart();
  } else {
    out.printf("# unknown command '%s' (try help)\n", cmd.c_str());
  }
}

// Read command lines typed on USB serial (always active, not just in debug mode)
void handleSerialCommands() {
#if ENABLE_SERIAL_DEBUG
  while (Serial.available()) {
    char c = (char)Serial.read();
    if (c == '\n' || c == '\r') {
      if (debugSerialLine.length()) {
        String l = debugSerialLine;
        debugSerialLine = "";
        if (l.startsWith("otakey ")) {
          // Serial-only: never reachable from the network command paths
          String key = l.substring(7);
          key.trim();
          if (key == "clear") {
            saveOtaKey("");
            Serial.println("# WiFi update key cleared (WiFi updates disabled)");
          } else if (key.length() < OTA_KEY_MIN_LEN) {
            Serial.printf("# key too short (min %d chars)\n", OTA_KEY_MIN_LEN);
          } else {
            saveOtaKey(key);
            Serial.println("# WiFi update key saved");
          }
        } else {
          handleDebugCommand(l, Serial);
        }
      }
    } else if (debugSerialLine.length() < 200) {
      debugSerialLine += c;
    }
  }
#endif
}

static const char DEBUG_PAGE[] PROGMEM = R"rawliteral(<!DOCTYPE html>
<html><head><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Pavloff Debug</title>
<style>body{font-family:sans-serif;max-width:560px;margin:30px auto;padding:0 16px;background:#1a1a2e;color:#e0e0e0}
h1{color:#0ff;font-size:1.3em}pre{background:#16213e;padding:12px;border-radius:6px;white-space:pre-wrap;font-size:12px}
input{padding:8px;margin:4px 0;width:100%;box-sizing:border-box}button{background:#0ff;border:0;padding:10px 18px;border-radius:4px;font-weight:bold}</style>
</head><body><h1>Pavloff Debug</h1>
<pre id="s">loading…</pre>
<h3>Command</h3><form onsubmit="run(event)"><input id="c" placeholder="status, set repAccel 0.2, reset, mark squat …"><button>Send</button></form>
<h3>WiFi network</h3><form method="POST" action="/wifi"><input name="ssid" placeholder="SSID"><input name="pass" type="password" placeholder="Password"><button>Save &amp; reboot</button></form>
<p>Raw stream: <code>nc &lt;ip&gt; 3333</code></p>
<script>
function load(){fetch('/cmd?c=status').then(r=>r.text()).then(t=>document.getElementById('s').textContent=t)}
function run(e){e.preventDefault();fetch('/cmd?c='+encodeURIComponent(document.getElementById('c').value)).then(r=>r.text()).then(t=>{document.getElementById('s').textContent=t})}
load();setInterval(load,3000);
</script></body></html>)rawliteral";

void startWifiDebug() {
  DEBUG_PRINTLN("\n=== Starting WiFi Debug Mode ===");

  // WiFi needs a stable clock; disable automatic light sleep while debugging
  esp_pm_config_esp32s3_t pm_config;
  pm_config.max_freq_mhz = 80;
  pm_config.min_freq_mhz = 80;
  pm_config.light_sleep_enable = false;
  esp_pm_configure(&pm_config);

  String ssid, pass;
  loadWifiCredentials(ssid, pass);

  WiFi.persistent(false);
  WiFi.setHostname(DEBUG_HOSTNAME);

  if (ssid.length() > 0) {
    DEBUG_PRINT("Connecting to WiFi '");
    DEBUG_PRINT(ssid);
    DEBUG_PRINTLN("'...");
    WiFi.mode(WIFI_STA);
    WiFi.setAutoReconnect(true);
    WiFi.begin(ssid.c_str(), pass.c_str());
    unsigned long start = millis();
    bool ledOn = false;
    while (WiFi.status() != WL_CONNECTED && millis() - start < DEBUG_STA_TIMEOUT_MS) {
      ledOn = !ledOn;
      ledcWrite(LED_PWM_CHANNEL, ledOn ? 200 : 0);
      delay(100);
    }
    debugStaConnected = (WiFi.status() == WL_CONNECTED);
  }

  if (debugStaConnected) {
    DEBUG_PRINT("WiFi connected, IP: ");
    DEBUG_PRINTLN(WiFi.localIP());
  } else {
    DEBUG_PRINTLN(ssid.length() ? "WiFi connect FAILED - starting AP" : "No WiFi saved - starting AP");
    WiFi.disconnect(true);
    WiFi.mode(WIFI_AP);
    WiFi.softAP(DEBUG_AP_SSID, DEBUG_AP_PASSWORD);
    debugApActive = true;
    DEBUG_PRINT("AP '" DEBUG_AP_SSID "' IP: ");
    DEBUG_PRINTLN(WiFi.softAPIP());
  }

  if (MDNS.begin(DEBUG_HOSTNAME)) {
    MDNS.addService("http", "tcp", 80);
    MDNS.addService("pavloff", "tcp", DEBUG_STREAM_PORT);
  }

  debugHttp = new WebServer(80);
  debugHttp->enableCORS(true);
  debugHttp->on("/", HTTP_GET, []() { debugHttp->send_P(200, "text/html", DEBUG_PAGE); });
  debugHttp->on("/cmd", HTTP_GET, []() {
    StringPrint sp;
    handleDebugCommand(debugHttp->arg("c"), sp);
    debugHttp->send(200, "text/plain", sp.s);
  });
  debugHttp->on("/wifi", HTTP_POST, []() {
    String s = debugHttp->arg("ssid");
    if (s.length() == 0) { debugHttp->send(400, "text/plain", "ssid required"); return; }
    saveWifiCredentials(s, debugHttp->arg("pass"));
    debugHttp->send(200, "text/plain", "Saved. Rebooting and joining " + s +
                    ". Then open http://" DEBUG_HOSTNAME ".local");
    delay(500);
    ESP.restart();
  });

  // Key-protected firmware update over WiFi (see loadOtaKey). Auth is checked
  // before any upload data is written to flash.
  static bool otaAuthorized = false;
  debugHttp->on("/update", HTTP_POST,
    []() {
      if (!otaAuthorized) return;  // response already sent by upload handler
      bool ok = !Update.hasError();
      debugHttp->send(ok ? 200 : 500, "text/plain", ok ? "Update successful, rebooting\n" : "Update failed\n");
      if (ok) { delay(500); ESP.restart(); }
    },
    []() {
      HTTPUpload& upload = debugHttp->upload();
      if (upload.status == UPLOAD_FILE_START) {
        String key = loadOtaKey();
        otaAuthorized = key.length() >= OTA_KEY_MIN_LEN && debugHttp->authenticate("pavloff", key.c_str());
        if (!otaAuthorized) {
          debugEvent("OTA_DENIED", debugHttp->client().remoteIP().toString().c_str());
          debugHttp->send(key.length() ? 401 : 403, "text/plain",
                          key.length() ? "Unauthorized\n" : "WiFi update disabled: no key set (set over USB)\n");
          return;
        }
        debugEvent("OTA_START", upload.filename.c_str());
        Update.begin(UPDATE_SIZE_UNKNOWN);
      } else if (!otaAuthorized) {
        return;
      } else if (upload.status == UPLOAD_FILE_WRITE) {
        Update.write(upload.buf, upload.currentSize);
      } else if (upload.status == UPLOAD_FILE_END) {
        Update.end(true);
      } else if (upload.status == UPLOAD_FILE_ABORTED) {
        Update.abort();
      }
    });
  debugHttp->begin();

  debugTcp = new WiFiServer(DEBUG_STREAM_PORT);
  debugTcp->begin();
  debugTcp->setNoDelay(true);

  DEBUG_PRINT("Stream: tcp port ");
  DEBUG_PRINTLN(DEBUG_STREAM_PORT);
  DEBUG_PRINTLN("Idle deep sleep is DISABLED while in debug mode");
}

void serviceWifiDebug() {
  if (!wifiDebugMode || debugHttp == nullptr) return;
  debugHttp->handleClient();

  if (debugTcp->hasClient()) {
    WiFiClient incoming = debugTcp->available();
    if (debugClient && debugClient.connected()) {
      debugClient.println("# another client connected, closing");
      debugClient.stop();
    }
    debugClient = incoming;
    debugClient.setNoDelay(true);
    debugTxLen = 0;
    debugClient.print("# Pavloff debug stream. Type 'help' for commands.\n");
    debugPrintStatus(debugClient);
    debugClient.print(DEBUG_CSV_HEADER);
    debugEvent("CLIENT", debugClient.remoteIP().toString().c_str());
  }

  if (debugClient && debugClient.connected()) {
    while (debugClient.available()) {
      char c = (char)debugClient.read();
      if (c == '\n' || c == '\r') {
        if (debugClientLine.length()) {
          String l = debugClientLine;
          debugClientLine = "";
          debugFlush();  // keep replies in order with the data
          handleDebugCommand(l, debugClient);
        }
      } else if (debugClientLine.length() < 200) {
        debugClientLine += c;
      }
    }
    if (millis() - debugLastFlush >= DEBUG_FLUSH_INTERVAL_MS) debugFlush();
  }
}
