/* Copyright 2026 Anthropic PBC
 * SPDX-License-Identifier: Apache-2.0
 */

#include <stdint.h>

int64_t beta_fold(int64_t x, int64_t y, int64_t z) {
    return (x ^ y) + z * 3;
}

int32_t beta_tag(int32_t v) {
    return v + 100;
}
