#include "utils/Metrics.h"

#include <cmath>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <vector>

int main() {
    const dlp::RunStats baseline = dlp::RunStats::from_times({2.0, 2.0});
    const dlp::RunStats faster = dlp::RunStats::from_times({1.0, 1.0});

    if (baseline.speedup(baseline.mean_s) != 1.0 ||
        faster.speedup(baseline.mean_s) != 2.0 ||
        faster.efficiency(baseline.mean_s, 4) != 0.5 ||
        faster.min_s != 1.0 || faster.max_s != 1.0 || faster.stddev_s != 0.0) {
        std::cerr << "benchmark metric calculation failed\n";
        return 1;
    }

    if (!std::isnan(faster.speedup(0.0)) ||
        !std::isnan(faster.efficiency(baseline.mean_s, 0))) {
        std::cerr << "invalid comparison inputs must not produce metrics\n";
        return 1;
    }

    for (double invalid_time : {0.0, -1.0, std::numeric_limits<double>::infinity(),
                                std::numeric_limits<double>::quiet_NaN()}) {
        try {
            (void)dlp::RunStats::from_times({invalid_time});
        } catch (const std::invalid_argument&) {
            continue;
        }
        std::cerr << "invalid run time was accepted\n";
        return 1;
    }

    return 0;
}