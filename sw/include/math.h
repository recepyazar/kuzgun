#ifndef KZ_MATH_H
#define KZ_MATH_H
static inline double fabs(double x) { return x < 0 ? -x : x; }
static inline double fma(double a, double b, double c) { return __builtin_fma(a, b, c); }
static inline float fmaf(float a, float b, float c) { return __builtin_fmaf(a, b, c); }
#endif
