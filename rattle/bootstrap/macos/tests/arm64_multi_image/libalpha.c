/* Copyright 2026 Anthropic PBC
 * SPDX-License-Identifier: Apache-2.0
 */

#include <stdint.h>

int64_t alpha_mix(int64_t a, int64_t b) {
    return a * 7 + b;
}

double alpha_scale(double x) {
    return x * 1.5;
}
