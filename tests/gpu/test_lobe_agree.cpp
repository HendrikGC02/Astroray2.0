// SPDX-License-Identifier: Apache-2.0
// CPU/GPU agreement of the lobe weight f |cos| / pdf (0005 Verification 5), on 10^6 fixed host-generated
// samples per lobe: no-FMA GPU against CPU float (step ii), production GPU against CPU double (step
// iii), both reduced by the agreement harness to the p99.9 and the outlier count. A lobe adds a kernel to
// tests/gpu/kernels/lobe_agree.cu, its row layout, parameters and sample function to
// tests/common/lobe_checks.h, an input builder here and a line to kRows; no other lobe's rows change.
// The double reference is in test_lobe_agree_f64.cpp.
// Ref: docs/decisions/0002-kernel-architecture.md D12 (presets and outlier rule), 0005 Verification
// 5 (p99.9 relative error at most 1e-4 against a double reference), 0009 d17.
#include <doctest.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

#include "agree.h"
#include "common/lobe_checks.h"
#include "host/device.h"

using namespace astroray;
using namespace astroray::agree;

namespace astroray::agree {
Results cpu_lobe_weights_f64(bool metal, const Inputs& in);
}

namespace {

constexpr double kPi = 3.14159265358979323846;

std::string prod_module(const char* name) { return std::string(AR_TEST_KERNEL_DIR) + "/" + name + ".cubin"; }
std::string nofma_module(const char* name) { return std::string(AR_TEST_KERNEL_NOFMA_DIR) + "/" + name + ".cubin"; }

// wo with cos theta_o uniform over [0.05, 1] (the lowest of Verification 1's grid) and azimuth
// uniform, from sampler dimensions d0 and d1.
void fill_wo(float* row, uint32_t i) {
  const double mu = 0.05 + 0.95 * unit(i, 0), phi = 2.0 * kPi * unit(i, 1), s = std::sqrt(1.0 - mu * mu);
  row[0] = float(s * std::cos(phi));
  row[1] = float(s * std::sin(phi));
  row[2] = float(mu);
}

// GGX row (ar::kGgxAgreeStride): wo, the sampler's two uniforms, roughness uniform over [0.05, 1]
// (alpha above the delta threshold).
Inputs make_ggx_inputs(uint32_t n) {
  Inputs in;
  in.n = n;
  in.stride = ar::kGgxAgreeStride;
  in.v.resize(size_t(n) * in.stride);
  for (uint32_t i = 0; i < n; ++i) {
    float* row = in.v.data() + size_t(i) * in.stride;
    fill_wo(row, i);
    row[3] = float(unit(i, 2));
    row[4] = float(unit(i, 3));
    row[5] = float(0.05 + 0.95 * unit(i, 4));
  }
  return in;
}

// Metal row (ar::kMetalAgreeStride): the same fields; its own builder so a change to one lobe's row does
// not move the other's.
Inputs make_metal_inputs(uint32_t n) {
  Inputs in;
  in.n = n;
  in.stride = ar::kMetalAgreeStride;
  in.v.resize(size_t(n) * in.stride);
  for (uint32_t i = 0; i < n; ++i) {
    float* row = in.v.data() + size_t(i) * in.stride;
    fill_wo(row, i);
    row[3] = float(unit(i, 2));
    row[4] = float(unit(i, 3));
    row[5] = float(0.05 + 0.95 * unit(i, 4));
  }
  return in;
}

// One row per lobe: its name, kernel, input builder and whether the references run metal.
struct LobeRow {
  const char* name;
  const char* kernel;
  Inputs (*build)(uint32_t);
  bool metal;
};
const LobeRow kRows[] = {{"ggx", "ar_lobe_agree_ggx", make_ggx_inputs, false}, {"metal", "ar_lobe_agree_metal", make_metal_inputs, true}};

Results cpu_float(const LobeRow& row, const Inputs& in) {
  Results r;
  r.n = in.n;
  r.stride = 4;
  r.v = lobe_check::weights(in.n, [&](size_t i) {
    const float* p = in.v.data() + i * size_t(in.stride);
    return row.metal ? ar::lobe_agree_sample_metal(p) : ar::lobe_agree_sample_ggx(p);
  });
  return r;
}

}  // namespace

TEST_SUITE("gate") {
  TEST_CASE("lobe_agree/ggx and metal weights") {
    host::Ledger ledger;
    auto dev = host::make_cuda_device(ledger, 0);
    for (const LobeRow& row : kRows) {
      const Inputs in = row.build(kInputs);
      const Results f32 = cpu_float(row, in), f64 = cpu_lobe_weights_f64(row.metal, in);
      // The fixture is not vacuous: nearly every sample is alive and the weights are not all one value.
      uint32_t alive = 0;
      for (uint32_t i = 0; i < in.n; ++i) alive += f64.v[size_t(i) * 4] > 0.0 ? 1u : 0u;
      INFO(row.name << " alive " << alive);
      CHECK(alive > in.n * 8 / 10);
      // The reference really is double: the float build differs from it by more than float rounding of
      // one operation somewhere (a float-built f64 translation unit would give exactly 0 here and pass
      // every comparison below vacuously).
      const Stats f32_vs_f64 = compare(f32, f64, Metric::REL_L2);
      std::printf("agree %s cpu float vs cpu f64: max=%.3e p99.9=%.3e\n", row.name, f32_vs_f64.max, f32_vs_f64.p999);
      CHECK(f32_vs_f64.max > 1e-6);

      const Results nofma = run_gpu(*dev, nofma_module("lobe_agree"), row.kernel, in, 4);
      const Verdict ii = report(row.name, "(ii) nofma vs cpu float", compare(nofma, f32, Metric::REL_L2), Cls::THROUGHPUT,
                                NOFMA_VS_CPU_FLOAT);
      CHECK_MESSAGE(ii.pass, ii.why);

      const Results prod = run_gpu(*dev, prod_module("lobe_agree"), row.kernel, in, 4);
      const Stats s = compare(prod, f64, Metric::REL_L2);
      const Verdict iii = report(row.name, "(iii) prod vs cpu f64", s, Cls::THROUGHPUT, PROD_VS_CPU_F64);
      CHECK_MESSAGE(iii.pass, iii.why);
      // 0005 Verification 5 is stricter than 0002 D12's 5e-4 for production against double.
      CHECK(s.p999 <= 1e-4);
      // The harness's own reduction (tests/common cannot call agree.h) gives the same p99.9.
      const lobe_check::WeightError w = lobe_check::weight_p999(prod.v, f64.v);
      CHECK(w.p999 == s.p999);
      CHECK(w.max == s.max);

      // The input of the worst error, once, so that the max can be read as a cause.
      size_t worst = 0;
      double worst_err = -1.0;
      for (uint32_t i = 0; i < in.n; ++i) {
        double d2 = 0.0, r2 = 0.0;
        for (int l = 0; l < 4; ++l) {
          const double a = prod.v[size_t(i) * 4 + l], b = f64.v[size_t(i) * 4 + l];
          d2 += (a - b) * (a - b);
          r2 += b * b;
        }
        const double e = r2 > 0.0 ? std::sqrt(d2 / r2) : 0.0;
        if (e > worst_err) worst_err = e, worst = i;
      }
      const float* r = in.v.data() + worst * in.stride;
      std::printf("agree %s worst (iii) input %zu: err %.3e wo (%.5f %.5f %.5f) u (%.6f %.6f) roughness %.4f weight lane0 gpu %.6g f64 %.6g\n",
                  row.name, worst, worst_err, r[0], r[1], r[2], r[3], r[4], r[5], prod.v[worst * 4], f64.v[worst * 4]);
    }
    CHECK(ledger.total() == 0);
  }
}
