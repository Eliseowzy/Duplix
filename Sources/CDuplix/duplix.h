#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

// Borrowed request bytes, owned reply. Free a non-null reply exactly once.
typedef struct { uint8_t *data; size_t len; } DuplixBuffer;
DuplixBuffer duplix_request(const uint8_t *bytes, size_t len);
void duplix_free(DuplixBuffer reply);

typedef struct { double voiced, quiet; uint8_t state; } DuplixVoice;
DuplixVoice duplix_feed(DuplixVoice voice, double level, double seconds);
uint8_t duplix_conflict(uint8_t activity, uint8_t scope);
bool duplix_matches(const uint8_t *lhs, const uint8_t *rhs, size_t len, int64_t tolerance, double fraction);
typedef struct { uint32_t steps, defers; } DuplixBudget;
bool duplix_charge(DuplixBudget *budget, bool deferred, bool invalid);
uint32_t duplix_max_steps(void);
uint32_t duplix_max_defers(void);
