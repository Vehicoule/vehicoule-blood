// Deterministic echo probe for the future D06 native host adapter.
// Blood calls probe_echo with an input slice and an output buffer, both
// length-bounded. The function copies input to output and reports the result
// through its return code: non-negative is the number of bytes written,
// negative is a PROBE_ERR_* failure code. No allocation, no I/O, no state.

#include <stdint.h>
#include <string.h>

// Maximum accepted input length in bytes.
#define PROBE_INPUT_CAP 256u

// Failure codes (negative; success is >= 0).
enum {
  PROBE_ERR_NULL = -1,          // null pointer with nonzero length
  PROBE_ERR_INPUT_TOO_LONG = -2, // input exceeds PROBE_INPUT_CAP
  PROBE_ERR_OUTPUT_SHORT = -3,   // output buffer smaller than input
};

int64_t probe_echo(const uint8_t *in, uint64_t in_len, uint8_t *out,
                   uint64_t out_cap) {
  if (in_len > 0 && in == NULL) return PROBE_ERR_NULL;
  if (out_cap > 0 && out == NULL) return PROBE_ERR_NULL;
  if (in_len > PROBE_INPUT_CAP) return PROBE_ERR_INPUT_TOO_LONG;
  if (out_cap < in_len) return PROBE_ERR_OUTPUT_SHORT;
  if (in_len > 0) memcpy(out, in, (size_t)in_len);
  return (int64_t)in_len;
}
