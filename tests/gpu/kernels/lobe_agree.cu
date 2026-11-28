// SPDX-License-Identifier: Apache-2.0
// Test-only module (never embedded): the weight f cos / pdf of one lobe sample per input, for the
// CPU/GPU agreement of every lobe (0005 Verification 5). Each lobe adds one kernel here and one row to
// tests/gpu/test_lobe_agree.cpp. The row layout, the fixed lobe parameters and the weight are the
// functions of tests/common/lobe_checks.h that the CPU float and double references run too.
// Ref: docs/decisions/0002-kernel-architecture.md D12; 0005 Verification 5; 0009 d17.
#include "../../common/lobe_checks.h"

// Inputs per row: the lobe's own layout (ar::kGgxAgreeStride, ar::kMetalAgreeStride floats). Output: the 4 lanes of the weight.
extern "C" __global__ void ar_lobe_agree_ggx(const float* in, float* out, uint32_t n) {
  const uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i >= n) return;
  const ar::Spec w = ar::lobe_agree_weight(ar::lobe_agree_sample_ggx(in + ar::kGgxAgreeStride * i));
  for (int l = 0; l < 4; ++l) out[4u * i + l] = w.v[l];
}

extern "C" __global__ void ar_lobe_agree_metal(const float* in, float* out, uint32_t n) {
  const uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i >= n) return;
  const ar::Spec w = ar::lobe_agree_weight(ar::lobe_agree_sample_metal(in + ar::kMetalAgreeStride * i));
  for (int l = 0; l < 4; ++l) out[4u * i + l] = w.v[l];
}
