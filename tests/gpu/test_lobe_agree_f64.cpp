// SPDX-License-Identifier: Apache-2.0
// The CPU double reference of the lobe weight agreement: the production lobe headers compiled with
// AR_REAL_DOUBLE, so the production GPU build is compared with the same source in double (0002 D3).
// The tests and the float reference are in test_lobe_agree.cpp.
// Ref: docs/decisions/0002-kernel-architecture.md D3, D12; 0005 Verification 5.
#if !defined(AR_REAL_DOUBLE)
#define AR_REAL_DOUBLE
#endif
#include <cstdint>

#include "agree.h"
#include "common/lobe_checks.h"

namespace astroray::agree {

// Float inputs widen exactly; `metal` selects the lobe. Out stride is 4 lanes.
Results cpu_lobe_weights_f64(bool metal, const Inputs& in) {
  Results r;
  r.n = in.n;
  r.stride = 4;
  r.v = lobe_check::weights(in.n, [&](size_t i) {
    const float* row = in.v.data() + i * size_t(in.stride);
    return metal ? ar::lobe_agree_sample_metal(row) : ar::lobe_agree_sample_ggx(row);
  });
  return r;
}

}  // namespace astroray::agree
