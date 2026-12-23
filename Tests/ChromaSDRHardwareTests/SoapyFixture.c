// Compiled only by SoapyTXTests into a temporary library, in a separate process.
#include "../../Sources/CSoapyABI/SoapyABI.h"
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef ChromaSoapyRange Range;
static int stream;
static char scenario[32], port[8];
static double rate, gain, bandwidth, frequency;
static size_t total;
static bool is(const char *mode) { return strcmp(scenario, mode) == 0; }
static bool rx_case(void) { return is("signed8") || is("signed12") || is("float"); }
static const char *stream_format(void) {
    if (is("signed8") || is("badScale")) return "CS8";
    if (is("integer") || is("signed12")) return "CS16";
    return "CF32";
}
static void log_event(const char *event) {
    FILE *log = fopen(getenv("CHROMASDR_TEST_SOAPY_LOG"), "a");
    fprintf(log, "%s %s %.2f %zu\n", scenario, event, gain, total);
    fclose(log);
}

const char *SoapySDR_getABIVersion(void) { return "0.8"; }
void SoapySDR_free(void *ptr) { free(ptr); }
const char *SoapySDRDevice_lastError(void) { return "fixture error"; }
void *SoapySDRDevice_makeStrArgs(const char *args) {
    if (sscanf(args, "case=%31[^,],driver=chromasdrtest", scenario) != 1 || stream != 0) return NULL;
    total = 0;
    rate = 2097152;
    gain = bandwidth = frequency = 0;
    strcpy(port, "A");
    return &stream;
}
int SoapySDRDevice_unmake(void *radio) { log_event("release"); return stream == 0 ? 0 : -2; }
size_t SoapySDRDevice_getNumChannels(void *radio, int dir) { return dir == 0 ? 2 : is("both") || is("badGainDuplex") || rx_case(); }
char *SoapySDRDevice_getHardwareKey(void *radio) { return strdup("Test"); }
ChromaSoapyKwargs SoapySDRDevice_getHardwareInfo(void *radio) {
    static char *keys[] = {"serial"}, *vals[] = {"test-001"};
    return (ChromaSoapyKwargs){1, keys, vals};
}
void SoapySDRKwargs_clear(ChromaSoapyKwargs *args) {}
#define CHANNEL void *radio, int dir, size_t ch
char *SoapySDRDevice_getAntenna(CHANNEL) { return strdup(port); }
int SoapySDRDevice_setAntenna(CHANNEL, const char *name) {
    if (dir != 0 || strcmp(name,"B")) return -2;
    strcpy(port, name);
    return 0;
}
char **SoapySDRDevice_listAntennas(CHANNEL, size_t *count) {
    *count = 2;
    char **names = calloc(*count, sizeof(char *));
    names[0] = strdup("A");
    names[1] = strdup("B");
    return names;
}
char **SoapySDRDevice_getStreamFormats(CHANNEL, size_t *count) {
    *count = 1;
    char **names = calloc(*count, sizeof(char *));
    names[0] = strdup(stream_format());
    return names;
}
char *SoapySDRDevice_getNativeStreamFormat(CHANNEL, double *scale) {
    *scale = is("signed8") ? 128 : is("signed12") ? 2048 : 32768;
    return strdup(stream_format());
}
Range SoapySDRDevice_getGainRange(CHANNEL) {
    if (dir == 0 && (is("badGain") || is("badGainDuplex"))) return (Range){NAN,NAN,0};
    if (is("fixedGain")) return (Range){0,0,0};
    return (Range){0,89,1};
}
bool SoapySDRDevice_hasGainMode(CHANNEL) { return false; }
double *SoapySDRDevice_listSampleRates(CHANNEL, size_t *count) {
    *count = 1;
    double *rates = malloc(sizeof(double));
    *rates = dir == 0 ? 2097152 : 2048000;
    return rates;
}
Range *SoapySDRDevice_getSampleRateRange(CHANNEL, size_t *count) { *count = 0; return NULL; }
Range *SoapySDRDevice_getFrequencyRange(CHANNEL, size_t *count) {
    *count = 1;
    Range *range = malloc(sizeof(Range));
    *range = dir == 0 ? (Range){325e6,3800e6,1} : (Range){1e6,100e6,1};
    return range;
}
Range *SoapySDRDevice_getBandwidthRange(CHANNEL, size_t *count) {
    *count = 1;
    Range *range = malloc(sizeof(Range));
    *range = (Range){1e6,5e6,1};
    return range;
}
int SoapySDRDevice_setFrequency(CHANNEL, double hz, void *args) {
    frequency = hz - (is("mismatch") ? 100000 : 2);
    return 0;
}
int SoapySDRDevice_setBandwidth(CHANNEL, double value) { bandwidth = value; return 0; }
int SoapySDRDevice_setGain(CHANNEL, double value) {
    if (is("gainFailure") && stream == 2 && value == 0) return 0;
    gain = value;
    return 0;
}
int SoapySDRDevice_setSampleRate(CHANNEL, double value) { rate = value - 1; return 0; }
double SoapySDRDevice_getBandwidth(CHANNEL) { return bandwidth; }
double SoapySDRDevice_getFrequency(CHANNEL) { return frequency; }
double SoapySDRDevice_getGain(CHANNEL) { return gain; }
double SoapySDRDevice_getSampleRate(CHANNEL) { return rate; }

void *SoapySDRDevice_setupStream(void *radio, int dir, const char *format, const size_t *channels, size_t count, void *args) {
    if (count != 1 || gain != 0 || strcmp(format, stream_format())) return NULL;
    if (dir == 1) {
        if (!rx_case() || *channels != 0) return NULL;
    } else if (*channels != 1 || strcmp(port,"B")) return NULL;
    stream = 1;
    log_event("setup");
    return &stream;
}
size_t SoapySDRDevice_getStreamMTU(void *radio, void *handle) { return 4096; }
int SoapySDRDevice_activateStream(void *radio, void *handle, int flags, long long timeNs, size_t count) {
    if (stream != 1 || (gain != 59 && !(rx_case() && gain == 0))) return -2;
    stream = 2;
    log_event("activate");
    return 0;
}
int SoapySDRDevice_deactivateStream(void *radio, void *handle, int flags, long long timeNs) {
    if (stream != 2) return -2;
    stream = 1;
    log_event("deactivate");
    return is("deactivateFailure") ? -2 : 0;
}
int SoapySDRDevice_closeStream(void *radio, void *handle) {
    if (stream != 1) return -2;
    stream = 0;
    log_event("close");
    return 0;
}
int SoapySDRDevice_readStream(void *radio, void *handle, void **buffs, size_t count, int *flags, long long *timeNs, long timeout) {
    if (stream != 2 || count < 2 || !rx_case()) return -2;
    if (is("signed8")) memcpy(buffs[0], (int8_t[]){-128, 64, 32, 0}, 4);
    if (is("signed12")) memcpy(buffs[0], (int16_t[]){-2048, 1024, 512, 0}, 8);
    if (is("float")) memcpy(buffs[0], (float[]){-1, 0.5f, 0.25f, 0}, 16);
    usleep(2000);
    return 2;
}
int SoapySDRDevice_writeStream(void *radio, void *handle, const void *const *buffs, size_t count, int *flags, long long timeNs, long timeout) {
    if (stream != 2 || count > 4096 || gain != 59 || timeout != 50000 || is("writeFailure")) return -2;
    if (is("timeout")) return -1;
    size_t sent = count > 2039 ? 2039 : count; // force partial writes
    if (is("signed12") && ((const int16_t *)buffs[0])[0] != 100) return -2;
    if (is("signed8") && ((const int8_t *)buffs[0])[0] != 6) return -2;
    if (is("integer") && ((const int16_t *)buffs[0])[0] != 1600) return -2;
    if (is("both") && count > 1 && ((const float *)buffs[0])[0] != 100.0f / 2048) return -2;
    total += sent;
    if ((*flags & 2) && count == sent) log_event("end");
    usleep(100);
    return (int)sent;
}
