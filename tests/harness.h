#pragma once
// A very small check framework for the offline harnesses. CHECK records a
// failure and carries on, so one run reports everything that is wrong.
#include <cstdio>
#include <cmath>
#include <string>
#include "util.h"

extern int g_failures;
extern int g_checks;

#define CHECK(cond) do { ++g_checks; if (!(cond)) { ++g_failures; \
    std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); } } while (0)
#define CHECK_NEAR(a, b, tol) do { ++g_checks; double _a = (a), _b = (b); \
    if (!(std::fabs(_a - _b) <= (tol))) { ++g_failures; \
    std::fprintf(stderr, "FAIL %s:%d: %s = %g, expected %g +- %g\n", __FILE__, __LINE__, \
                 #a, _a, _b, (double)(tol)); } } while (0)
#define CHECK_EQ_W(a, b) do { ++g_checks; std::wstring _a = (a), _b = (b); \
    if (_a != _b) { ++g_failures; std::fprintf(stderr, "FAIL %s:%d: %s = \"%s\", expected \"%s\"\n", \
    __FILE__, __LINE__, #a, Utf8(_a).c_str(), Utf8(_b).c_str()); } } while (0)

// Each harness defines this; main() in harness.cpp calls it and reports.
void RunTests();
