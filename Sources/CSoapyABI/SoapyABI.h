#pragma once

// SoapySDR 0.8 returns gain ranges by value. Swift needs the C calling
// convention for this type. No runtime headers or link dependency.
typedef struct {
    double minimum;
    double maximum;
    double step;
} ChromaSoapyRange;

#include <stddef.h>
typedef struct {
    size_t size;
    char **keys;
    char **vals;
} ChromaSoapyKwargs;
