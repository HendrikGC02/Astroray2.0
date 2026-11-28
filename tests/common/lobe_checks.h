// SPDX-License-Identifier: Apache-2.0
// The checks every lobe test makes, once: white furnace, chi-squared of the sampler against the pdf over
// the full sphere, the pdf integral against the dead fraction, and the CPU/GPU weight agreement rows.
// A lobe is three callables in its local shading frame (z = normal): sample(wo, u, u_lobe) -> LobeSample,
// eval(wo, wi) -> LobeEval and pdf(wo, wi) -> Real; a stack or any lobe that works in
// world space wraps itself in lambdas that convert. The functions measure and return; the check_*
// wrappers print and CHECK. Everything is header-only templates because tests/common is compiled
// into both test executables, and `Real` is the including translation unit's (float, or double in an
// ar-f64 copy), which is how weight_p999 gets its double reference: the f64 unit computes the weights.
// Ref: docs/decisions/0005-material-model.md Verification 1 (furnace: importance-sampled directions,
// per-lane mean of f cos / pdf), 2 (chi-squared per lobe in the Mitsuba chi2.py manner, integration
// resolution at least 8, Sidak-corrected significance, pdf integral equal to 1 minus the dead
// fraction within 1e-3; the 4 binomial standard errors added to that 1e-3 for the measured fraction
// are the old lobe_stack chi2 case's own allowance, not V2's), 5 (p99.9 relative error of f cos / pdf
// against a double reference);
// tests/common/stat.h (families, energy_test, chi2 pooling and the re-run at 2x resolution).
// Power: at the suites' usual n = 256,000, ires 8, the chi-squared alone catches a 2 % normalisation error
// only about three times in four; the deterministic pdf-integral checks are what pin normalisation.
#pragma once
#include "core/real.h"
#include "core/spectrum.h"
#include "core/vec.h"
#include "material/lobes/ggx.h"
#include "material/lobes/lobe.h"
#include "material/lobes/metal.h"
#include "portability.h"

AR_NS_BEGIN

// The weight agreement fixtures (tests/gpu/test_lobe_agree.cpp), one row layout per lobe so that a lobe
// that needs more inputs (alpha_y, eta, the lobe-choice uniform) adds its own sample function, stride
// and builder without touching another lobe's rows. The fixed lobe parameters live here so that the CUDA
// module, the float reference and the double reference run one function.
// GGX row: wo.x, wo.y, wo.z, u1, u2, roughness.
inline constexpr int kGgxAgreeStride = 6;
// Metal row: wo.x, wo.y, wo.z, u1, u2, roughness.
inline constexpr int kMetalAgreeStride = 6;

AR_FN GgxParams lobe_agree_ggx_params(Real roughness) {
  GgxParams p;
  const float color[4] = {1.0f, 0.9f, 0.6f, 0.3f};
  const float ior[4] = {1.3f, 1.5f, 1.7f, 0.9f};
  for (int i = 0; i < kLanes; ++i) {
    p.specular_color.v[i] = Real(color[i]);
    p.specular_ior.v[i] = Real(ior[i]);
  }
  p.specular_weight = Real(0.8f);
  p.roughness = roughness;
  return p;
}

AR_FN MetalParams lobe_agree_metal_params(Real roughness) {
  MetalParams p;
  const float base[4] = {0.9f, 0.7f, 0.5f, 0.95f};
  const float tint[4] = {1.0f, 0.8f, 0.6f, 0.3f};
  for (int i = 0; i < kLanes; ++i) {
    p.base_color.v[i] = Real(base[i]);
    p.specular_color.v[i] = Real(tint[i]);
  }
  p.base_weight = Real(0.9f);
  p.specular_weight = Real(0.8f);
  p.roughness = roughness;
  return p;
}

// f |cos| / pdf of the sampled direction, zero for "no sample". |cos| because a transmitted direction
// has wi.z < 0; the transmission lobes' eta^2 flux factor is the caller's (see furnace).
AR_FN Spec lobe_agree_weight(const LobeSample& s) {
  Spec w = spec_fill(Real(0));
  const Real c = s.wi.z < Real(0) ? -s.wi.z : s.wi.z;
  if (s.pdf > Real(0))
    for (int l = 0; l < kLanes; ++l) w.v[l] = s.f.v[l] * c / s.pdf;
  return w;
}

AR_FN LobeSample lobe_agree_sample_ggx(const float* row) {
  return ggx_sample(lobe_agree_ggx_params(Real(row[5])), Real3{Real(row[0]), Real(row[1]), Real(row[2])},
                    Real2{Real(row[3]), Real(row[4])}, TransportMode::Radiance);
}

AR_FN LobeSample lobe_agree_sample_metal(const float* row) {
  return metal_sample(lobe_agree_metal_params(Real(row[5])), Real3{Real(row[0]), Real(row[1]), Real(row[2])},
                      Real2{Real(row[3]), Real(row[4])}, TransportMode::Radiance);
}

AR_NS_END

#if !defined(__CUDACC__)
#include <doctest.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <limits>
#include <string>
#include <thread>
#include <vector>

#include "common/stat.h"

// The inline namespace keeps the float and double copies of an ar-f64 test file apart: members such as
// RandomUniforms::operator() mangle without their return type and would otherwise be merged by the
// linker (cf. core/real.h).
namespace astroray::lobe_check {
inline namespace AR_REAL_NS {

namespace st = astroray::stat;
using ar::LobeEval;
using ar::LobeSample;
using ar::Real;
using ar::Real2;
using ar::Real3;
using ar::Spec;
using ar::TransportMode;

constexpr double kPi = 3.14159265358979323846;

// ---- small vector helpers (double) --------------------------------------------------------------

struct D3 {
  double x, y, z;
};
inline D3 to_d3(Real3 v) { return D3{double(v.x), double(v.y), double(v.z)}; }
inline Real3 to_real3(D3 v) { return Real3{Real(v.x), Real(v.y), Real(v.z)}; }
inline double dot3(D3 a, D3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
inline D3 cross3(D3 a, D3 b) { return D3{a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}; }
inline D3 norm3(D3 a) {
  const double l = std::sqrt(dot3(a, a));
  return D3{a.x / l, a.y / l, a.z / l};
}
inline Real3 dir_from(double z, double phi) {
  const double s = std::sqrt(std::fmax(0.0, 1.0 - z * z));
  return Real3{Real(s * std::cos(phi)), Real(s * std::sin(phi)), Real(z)};
}
// The mirror direction of wo about the normal: the axis of a glossy lobe's cells.
inline D3 mirror_axis(Real3 wo) { return norm3(D3{-double(wo.x), -double(wo.y), double(wo.z)}); }

// splitmix64; the kernel sampler is not under test here.
struct Rng {
  uint64_t s;
  double next() {
    s += 0x9E3779B97F4A7C15ull;
    uint64_t z = s;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    z ^= z >> 31;
    return static_cast<double>(z >> 11) * (1.0 / 9007199254740992.0);
  }
};

// A lobe as three callables (see the file comment): sample(wo, u, u_lobe) takes the two direction
// uniforms and a third for a choice among a stack's lobes (a lobe without a choice ignores it, as the
// existing ones do), eval(wo, wi) and pdf(wo, wi).
template <class S, class E, class P>
struct Lobe {
  S sample;
  E eval;
  P pdf;
};
template <class S, class E, class P>
Lobe<S, E, P> make_lobe(S s, E e, P p) {
  return Lobe<S, E, P>{s, e, p};
}

// The uniforms of one sample: u for the direction, lobe for the choice among a stack's lobes.
struct Uniforms3 {
  Real2 u;
  Real lobe;
};

// ---- white furnace ----------------------------------------------------------------------------

// Uniform sources for furnace(): gen(k) -> Real2 for the k-th sample.
struct RandomUniforms {
  Rng rng;
  // The lobe uniform is a hash of the stream's state, so the two direction uniforms are the draws they
  // were before a third existed.
  Uniforms3 operator()(int64_t) {
    const double a = rng.next(), b = rng.next();
    Rng h{rng.s ^ 0x5851F42D4C957F2Dull};
    return Uniforms3{Real2{Real(a), Real(b)}, Real(h.next())};
  }
};

struct Furnace {
  int64_t n = 0;
  double mean[4] = {0, 0, 0, 0}, se[4] = {0, 0, 0, 0};
  double dead = 0.0;     // fraction of samples with pdf 0 ("no sample"); they count as weight 0
  int64_t nonfinite = 0;  // samples whose pdf is NaN, infinite or negative: their weight is NaN
  std::vector<double> w[4];  // the per-sample weights, kept only when asked (energy_test wants them)
};

// Per lane mean of f cos / pdf over n samples of the lobe at wo (Verification 1). A sample with a
// bad pdf poisons the mean with a NaN instead of being skipped (0004 D17).
// A flux factor of the sample that multiplies the weight: 1 for reflection; a transmitting lobe passes
// eta^2 (flux = radiance x eta^2, 0005 V1), e.g. `[eta](const LobeSample& s) { return
// (s.flags & ar::LOBE_TRANSMISSION) ? eta * eta : 1.0; }`.
struct UnitFlux {
  double operator()(const LobeSample&) const { return 1.0; }
};

template <class L, class G, class Fx = UnitFlux>
Furnace furnace(const L& lobe, Real3 wo, int64_t n, G&& gen, bool keep = false, Fx flux = Fx{}) {
  Furnace r;
  r.n = n;
  double sum[4] = {0, 0, 0, 0}, sq[4] = {0, 0, 0, 0};
  int64_t dead = 0;
  if (keep)
    for (auto& v : r.w) v.reserve(size_t(n));
  for (int64_t k = 0; k < n; ++k) {
    const Uniforms3 uu = gen(k);
    const LobeSample s = lobe.sample(wo, uu.u, uu.lobe);
    const bool bad = !std::isfinite(double(s.pdf)) || s.pdf < Real(0);
    const bool alive = s.pdf > Real(0);
    if (bad) ++r.nonfinite;
    if (!alive && !bad) ++dead;
    for (int l = 0; l < 4; ++l) {
      const double w = bad ? std::numeric_limits<double>::quiet_NaN()
                           : (alive ? double(s.f.v[l]) * std::fabs(double(s.wi.z)) / double(s.pdf) * flux(s) : 0.0);
      sum[l] += w;
      sq[l] += w * w;
      if (keep) r.w[l].push_back(w);
    }
  }
  r.dead = n ? double(dead) / double(n) : 0.0;
  for (int l = 0; l < 4; ++l) {
    r.mean[l] = sum[l] / double(n);
    r.se[l] = std::sqrt(std::fmax(0.0, sq[l] - double(n) * r.mean[l] * r.mean[l]) / double(n - 1) / double(n));
  }
  return r;
}

// Every lane inside [lo, hi] (the table of Verification 1). A NaN mean is outside.
inline bool in_band(const Furnace& f, double lo, double hi) {
  for (int l = 0; l < 4; ++l)
    if (!(f.mean[l] >= lo && f.mean[l] <= hi)) return false;
  return f.nonfinite == 0;
}

// Per lane z-test of the mean against `truth` at the family's per-test alpha (needs keep = true).
inline void energy(const st::Run& run, const Furnace& f, const double* truth, st::EnergyResult out[4]) {
  for (int l = 0; l < 4; ++l) out[l] = st::energy_test(run, f.w[l], truth[l]);
}

// Prints one line per lane and CHECKs the z-test. `tag` names the configuration.
inline void check_energy(const st::Run& run, const std::string& tag, const Furnace& f, const double* truth) {
  REQUIRE_MESSAGE(f.w[0].size() == size_t(f.n), "check_energy needs furnace(..., keep = true)");
  st::EnergyResult res[4];
  energy(run, f, truth, res);
  for (int l = 0; l < 4; ++l) {
    std::printf("  %s lane %d  mean %.7f truth %.7f  error %+.2e  se %.1e  z %+.2f\n", tag.c_str(), l, res[l].mean, truth[l],
                res[l].mean - truth[l], res[l].se, res[l].z);
    CHECK_MESSAGE(res[l].pass, res[l].message);
  }
}

// A zero-variance estimator (cosine sampling of a Lambertian): the z-test is meaningless there, so the
// mean must agree with the truth to a relative `tol`.
inline void check_exact(const std::string& tag, const Furnace& f, const double* truth, double tol) {
  for (int l = 0; l < 4; ++l) {
    std::printf("  %s lane %d  mean %.7f truth %.7f  error %+.2e (deterministic)\n", tag.c_str(), l, f.mean[l], truth[l],
                f.mean[l] - truth[l]);
    CHECK(std::fabs(f.mean[l] - truth[l]) <= tol * std::fmax(std::fabs(truth[l]), 1e-30));
  }
}

// CHECKs every lane inside [lo, hi]; the message names the configuration and, when given, the seed.
inline void check_band(const std::string& tag, const Furnace& f, double lo, double hi, const st::Run* run = nullptr) {
  for (int l = 0; l < 4; ++l) {
    INFO(tag << " lane=" << l << " E=" << f.mean[l] << " band [" << lo << ", " << hi << "]"
             << (run ? "; " + st::reproduce(*run) : std::string()));
    CHECK(f.mean[l] >= lo);
    CHECK(f.mean[l] <= hi);
  }
  CHECK(f.nonfinite == 0);
}

// ---- quadrature nodes (pdf integral and albedo truth) ------------------------------------------

// Midpoint rule over solid angle in (z, phi), the upper hemisphere or the whole sphere.
struct SolidAngle {
  int nz, nphi;
  bool sphere = false;
  template <class F>
  void operator()(Real3, F&& visit) const {
    const double zlo = sphere ? -1.0 : 0.0, dz = (sphere ? 2.0 : 1.0) / nz;
    for (int i = 0; i < nz; ++i) {
      const double z = zlo + (i + 0.5) * dz;
      for (int j = 0; j < nphi; ++j) {
        const double phi = 2.0 * kPi * (j + 0.5) / nphi;
        visit(dir_from(z, phi), dz * (2.0 * kPi / nphi));
      }
    }
  }
};

// Reflection about a half vector: wi = reflect(wo, m), dwi = 4 (wo.m) dm, midpoint rule in (s, phi)
// with tan(theta_m) = alpha tan(pi s / 2), which resolves lobes down to alpha 0.01. Covers only
// directions a reflection can reach (wo.m > 0, wi.z > 0), so it is for reflection lobes alone.
struct HalfVector {
  double alpha;
  int ns, nphi;
  // true keeps the nodes whose reflection falls below the horizon, so a pdf integral also proves the
  // density is zero there; false skips them (a quadrature of f cos, which is zero there anyway).
  bool below_horizon = false;
  template <class F>
  void operator()(Real3 wo, F&& visit) const {
    const D3 o = to_d3(wo);
    for (int i = 0; i < ns; ++i) {
      const double s = (i + 0.5) / ns;
      const double t = std::tan(0.5 * kPi * s);
      const double th = std::atan(alpha * t);
      const double c = std::cos(0.5 * kPi * s);
      const double dth = alpha / (c * c) * (0.5 * kPi) / (1.0 + alpha * alpha * t * t) / ns;
      for (int j = 0; j < nphi; ++j) {
        const double phi = 2.0 * kPi * (j + 0.5) / nphi;
        const D3 m{std::sin(th) * std::cos(phi), std::sin(th) * std::sin(phi), std::cos(th)};
        const double om = dot3(o, m);
        if (om <= 0.0) continue;
        const D3 wi{2 * om * m.x - o.x, 2 * om * m.y - o.y, 2 * om * m.z - o.z};
        if (wi.z <= 0.0 && !below_horizon) continue;
        visit(to_real3(wi), 4.0 * om * std::sin(th) * dth * (2.0 * kPi / nphi));
      }
    }
  }
};

// Integral of the lobe's pdf over wi on the nodes: 1 minus the dead fraction for a normalised sampler.
template <class L, class N>
double pdf_integral(const L& lobe, Real3 wo, const N& nodes) {
  double sum = 0.0;
  nodes(wo, [&](Real3 wi, double w) { sum += double(lobe.pdf(wo, wi)) * w; });
  return sum;
}

// Integral of f cos over wi per lane: the quadrature truth of the furnace, independent of the sampler.
template <class L, class N>
void albedo(const L& lobe, Real3 wo, const N& nodes, double out[4]) {
  for (int l = 0; l < 4; ++l) out[l] = 0.0;
  nodes(wo, [&](Real3 wi, double w) {
    const LobeEval e = lobe.eval(wo, wi);
    for (int l = 0; l < 4; ++l) out[l] += double(e.f.v[l]) * std::fabs(double(wi.z)) * w;
  });
}

// Fraction of n samples of the lobe with pdf exactly 0 (reflected below the horizon and lost), and the
// number whose pdf is NaN, infinite or negative, which are not "dead" and fail the check (0004 D17).
struct Dead {
  double fraction = 0.0;
  int64_t nonfinite = 0;
};
template <class L, class G>
Dead dead_fraction(const L& lobe, Real3 wo, int64_t n, G&& gen) {
  Dead d;
  int64_t dead = 0;
  for (int64_t k = 0; k < n; ++k) {
    const Uniforms3 uu = gen(k);
    const Real pdf = lobe.sample(wo, uu.u, uu.lobe).pdf;
    if (!std::isfinite(double(pdf)) || pdf < Real(0))
      ++d.nonfinite;
    else if (pdf == Real(0))
      ++dead;
  }
  d.fraction = double(dead) / double(n);
  return d;
}

// ---- chi-squared over the full sphere ---------------------------------------------------------

// The cells are bands of the polar angle from `axis` times 2 * ires azimuth sectors, covering the
// whole sphere so that a transmitting lobe, and a sampler that leaks into the wrong hemisphere, are seen
// (a sample in a cell of zero expected count fails by itself, st::chi2_test). lo > 0: ires bands with
// edges geometric from lo to pi (the first reaches from 0), which keeps a narrow glossy lobe, with
// the axis on its mirror direction, in many cells; lo = 0: 2 * ires bands equal in cos(theta), so each
// cell has the same solid angle. The expected count of a cell is n times the pdf integrated over the
// cell by a sub x sub midpoint rule in (angle or cos, azimuth), n = samples_per_cell * cells; the
// cells' integration is fixed-order, with the resolution doubled by the caller's re-run rather than
// refined per cell (st::chi2_with_retry runs ires then 2 ires; cells below 5 expected are pooled).
// Mitsuba's chi2.py integrates with an adaptive Simpson rule instead; the fixed sub is sized per
// lobe (48 for the narrow GGX cells, 12 for smooth ones) and a too-coarse sub shows up as a failure
// that vanishes at 2 ires, which the pdf-integral check then separates from a sampler fault.
struct Chi2Opts {
  D3 axis{0.0, 0.0, 1.0};
  double lo = 0.0;
  int sub = 48;
  double samples_per_cell = 2000.0;
  int ires = 8;
  uint64_t seed = 1;
  // Uniforms of the k-th sample at resolution ires; empty = RandomUniforms from `seed`.
  std::function<Uniforms3(int, uint64_t)> uniform;
};

struct Chi2Sphere {
  st::Chi2Result res;
  double pdf_integral = 0.0;  // sum of the expected counts over n, of the last resolution run
  double alive = 0.0;         // fraction of samples that were not "no sample"
  double n = 0.0;
  int64_t nonfinite = 0;  // samples with a NaN, infinite or negative pdf (last run); they fail the result
};

template <class L>
Chi2Sphere chi2_sphere(const st::Run& run, const L& lobe, Real3 wo, const Chi2Opts& o) {
  D3 e1, e2;
  if (std::fabs(o.axis.z) > 0.999999) {
    e1 = D3{1, 0, 0};
    e2 = cross3(o.axis, e1);
  } else {
    e1 = norm3(cross3(D3{0, 0, 1}, o.axis));
    e2 = cross3(o.axis, e1);
  }
  Chi2Sphere out;
  auto gen = [&](int ires) {
    const bool log_bands = o.lo > 0.0;
    const int nb = log_bands ? ires : 2 * ires, ns = 2 * ires, cells = nb * ns;
    const double n = o.samples_per_cell * cells;
    std::vector<double> edge(size_t(nb) + 1);
    if (log_bands) {
      edge[0] = 0.0;
      for (int k = 1; k <= nb; ++k) edge[size_t(k)] = kPi * std::exp(std::log(o.lo / kPi) * double(nb - k) / double(nb - 1));
    }
    st::Histogram h;
    h.observed.assign(size_t(cells), 0.0);
    h.expected.assign(size_t(cells), 0.0);
    for (int b = 0; b < nb; ++b)
      for (int s = 0; s < ns; ++s) {
        double e = 0.0;
        for (int a = 0; a < o.sub; ++a) {
          // Polar cosine and its solid-angle weight per unit azimuth.
          double ct, wt;
          if (log_bands) {
            const double th = edge[size_t(b)] + (edge[size_t(b) + 1] - edge[size_t(b)]) * (a + 0.5) / o.sub;
            ct = std::cos(th);
            wt = std::sin(th) * (edge[size_t(b) + 1] - edge[size_t(b)]);
          } else {
            ct = (double(b - nb / 2) + (a + 0.5) / o.sub) / double(nb / 2);
            wt = 2.0 / nb;
          }
          const double st_ = std::sqrt(std::fmax(0.0, 1.0 - ct * ct));
          for (int c = 0; c < o.sub; ++c) {
            const double ph = 2.0 * kPi * (s + (c + 0.5) / o.sub) / ns;
            const double cp = std::cos(ph), sp = std::sin(ph);
            const D3 wi{ct * o.axis.x + st_ * (cp * e1.x + sp * e2.x), ct * o.axis.y + st_ * (cp * e1.y + sp * e2.y),
                        ct * o.axis.z + st_ * (cp * e1.z + sp * e2.z)};
            e += double(lobe.pdf(wo, to_real3(wi))) * wt * (2.0 * kPi / ns);
          }
        }
        h.expected[size_t(b) * ns + s] = n * e / (double(o.sub) * o.sub);
      }
    out.pdf_integral = 0.0;
    for (double e : h.expected) out.pdf_integral += e / n;
    RandomUniforms rnd{Rng{o.seed}};
    int64_t alive = 0;
    out.nonfinite = 0;
    for (int64_t k = 0; k < int64_t(n); ++k) {
      const Uniforms3 uu = o.uniform ? o.uniform(ires, uint64_t(k)) : rnd(k);
      const LobeSample smp = lobe.sample(wo, uu.u, uu.lobe);
      if (!std::isfinite(double(smp.pdf)) || smp.pdf < Real(0)) {
        ++out.nonfinite;
        continue;
      }
      if (!(smp.pdf > Real(0))) continue;  // lost below the horizon; the expected counts already exclude it
      ++alive;
      const D3 w = to_d3(smp.wi);
      const double ct = std::fmin(1.0, std::fmax(-1.0, dot3(w, o.axis)));
      double ph = std::atan2(dot3(w, e2), dot3(w, e1));
      if (ph < 0) ph += 2.0 * kPi;
      int b;
      if (log_bands) {
        const double th = std::acos(ct);
        b = int(std::upper_bound(edge.begin(), edge.end(), th) - edge.begin()) - 1;
      } else {
        b = int(std::floor((ct + 1.0) * double(nb / 2)));
      }
      b = std::min(nb - 1, std::max(0, b));
      const int s = std::min(ns - 1, int(ph / (2.0 * kPi) * ns));
      h.observed[size_t(b) * ns + s] += 1.0;
    }
    out.alive = double(alive) / n;
    out.n = n;
    return h;
  };
  out.res = st::chi2_with_retry(run, gen, o.ires);
  if (out.nonfinite > 0) {
    out.res.pass = false;
    out.res.message +=
        "chi2: " + std::to_string(out.nonfinite) + " samples with a NaN, infinite or negative pdf; " + st::reproduce(run);
  }
  return out;
}

inline void check_chi2(const std::string& tag, const Chi2Sphere& c) {
  std::printf("%s: chi2 %.1f dof %d p %.4f%s\n", tag.c_str(), c.res.chi2, c.res.dof, c.res.p,
              c.res.retried ? " (retried at 2x)" : "");
  CHECK_MESSAGE(c.res.pass, c.res.message);
}

// Verification 2: the pdf integral equals 1 minus the measured dead fraction within 1e-3, plus 4
// binomial standard errors of that measured fraction.
inline bool pdf_matches_alive(const Chi2Sphere& c) {
  const double se = std::sqrt(std::fmax(c.alive * (1.0 - c.alive), 0.0) / c.n);
  return std::fabs(c.pdf_integral - c.alive) < 1e-3 + 4.0 * se;
}
inline void check_pdf_vs_dead(const std::string& tag, const Chi2Sphere& c) {
  std::printf("%s: pdf integral %.5f, alive fraction %.5f\n", tag.c_str(), c.pdf_integral, c.alive);
  CHECK(pdf_matches_alive(c));
}

// ---- weight agreement (Verification 5) ---------------------------------------------------------

// f cos / pdf of n samples, 4 lanes each, widened to double; sample_i(i) -> LobeSample, called from
// several threads (it must be a pure function of i). The weight is
// formed in Real by the function the CUDA module runs (lobe_agree_weight), so the reference and the
// device differ only in the lobe's arithmetic, never in this step.
template <class F>
std::vector<double> weights(size_t n, F&& sample_i) {
  std::vector<double> out(4 * n, 0.0);
  // Inputs are independent, so contiguous chunks on threads give the result of one thread.
  const size_t workers = std::min<size_t>(std::max(1u, std::thread::hardware_concurrency()), 8);
  const auto run = [&](size_t lo, size_t hi) {
    for (size_t i = lo; i < hi; ++i) {
      const Spec w = ar::lobe_agree_weight(sample_i(i));
      for (int l = 0; l < 4; ++l) out[4 * i + l] = double(w.v[l]);
    }
  };
  std::vector<std::thread> pool;
  for (size_t t = 1; t < workers; ++t) pool.emplace_back(run, n * t / workers, n * (t + 1) / workers);
  run(0, n / workers);
  for (std::thread& t : pool) t.join();
  return out;
}

struct WeightError {
  double max = 0.0, p999 = 0.0;
};
// 4-lane relative L2 error of `got` against `ref` per input, reduced to the max and the nearest-rank
// p99.9 (the reduction of tests/gpu/agree.h, written out here because tests/common cannot depend on
// it). A non-finite value, or a nonzero result against a zero reference, is an infinite error.
inline WeightError weight_p999(const std::vector<double>& got, const std::vector<double>& ref) {
  WeightError r;
  const size_t n = ref.size() / 4;
  REQUIRE(got.size() == ref.size());
  if (n == 0) return r;
  std::vector<double> err(n);
  for (size_t i = 0; i < n; ++i) {
    double d2 = 0.0, r2 = 0.0;
    bool finite = true;
    for (int l = 0; l < 4; ++l) {
      const double a = got[4 * i + l], b = ref[4 * i + l];
      finite = finite && std::isfinite(a) && std::isfinite(b);
      d2 += (a - b) * (a - b);
      r2 += b * b;
    }
    err[i] = !finite ? std::numeric_limits<double>::infinity() : (r2 > 0.0 ? std::sqrt(d2 / r2) : (d2 > 0.0 ? std::numeric_limits<double>::infinity() : 0.0));
  }
  std::sort(err.begin(), err.end());
  r.max = err.back();
  r.p999 = err[size_t(std::ceil(0.999 * double(n))) - 1];
  return r;
}

}  // namespace AR_REAL_NS
}  // namespace astroray::lobe_check
#endif
