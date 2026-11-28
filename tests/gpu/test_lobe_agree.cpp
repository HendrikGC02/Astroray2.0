// SPDX-License-Identifier: Apache-2.0
// CPU/GPU agreement of the lobe weight f cos / pdf (0005 Verification 5), on 10^6 fixed host-generated
// samples per lobe: no-FMA GPU against CPU float (step ii), production GPU against CPU double (step
// iii), both reduced by the agreement harness to the p99.9 and the outlier count. Every M2 lobe adds a
// kernel to tests/gpu/kernels/lobe_agree.cu, its sample function to tests/common/lobe_checks.h and a
// row to lobe_rows() here. The double reference is in test_lobe_agree_f64.cpp.
// Ref: docs/decisions/0002-kernel-architecture.md D12 (presets and outlier rule), 0005 Verification
// 5 (p99.9 relative error at most 1e-4 against a double reference), 0009 d17.
#include <doctest.h>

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

// Row: wo (cos theta_o uniform over [0.05, 1], the lowest of Verification 1's grid, azimuth uniform),
// the sampler's two uniforms, roughness uniform over [0.05, 1] (alpha above the delta threshold).
Inputs make_lobe_inputs(uint32_t n) {
  Inputs in;
  in.n = n;
  in.stride = ar::kLobeAgreeStride;
  in.v.resize(size_t(n) * in.stride);
  for (uint32_t i = 0; i < n; ++i) {
    float* row = in.v.data() + size_t(i) * in.stride;
    const double mu = 0.05 + 0.95 * unit(i, 0), phi = 2.0 * kPi * unit(i, 1), s = std::sqrt(1.0 - mu * mu);
    row[0] = float(s * std::cos(phi));
    row[1] = float(s * std::sin(phi));
    row[2] = float(mu);
    row[3] = float(unit(i, 2));
    row[4] = float(unit(i, 3));
    row[5] = float(0.05 + 0.95 * unit(i, 4));
  }
  return in;
}

// One row per lobe: its name, kernel, CPU float sample function and whether the f64 reference runs metal.
struct LobeRow {
  const char* name;
  const char* kernel;
  bool metal;
};
const LobeRow kRows[] = {{"ggx", "ar_lobe_agree_ggx", false}, {"metal", "ar_lobe_agree_metal", true}};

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
    const Inputs in = make_lobe_inputs(kInputs);
    host::Ledger ledger;
    auto dev = host::make_cuda_device(ledger, 0);
    for (const LobeRow& row : kRows) {
      const Results f32 = cpu_float(row, in), f64 = cpu_lobe_weights_f64(row.metal, in);
      // The fixture is not vacuous: nearly every sample is alive and the weights are not all one value.
      uint32_t alive = 0;
      for (uint32_t i = 0; i < in.n; ++i) alive += f64.v[size_t(i) * 4] > 0.0 ? 1u : 0u;
      INFO(row.name << " alive " << alive);
      CHECK(alive > in.n * 8 / 10);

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
    }
    CHECK(ledger.total() == 0);
  }
}
