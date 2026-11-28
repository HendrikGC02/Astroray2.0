// SPDX-License-Identifier: Apache-2.0
// The detection power of tests/common/lobe_checks.h: a harness that cannot fail would hide every
// later lobe. A Lambertian is the reference; three wrong ones (pdf off by 2 %, sampler rotated by
// 2 degrees, 2 % of the energy lost) must each be rejected, and the right one must pass 50 seeds.
// The checks here run in local families of their own: they are meant to fail, so they must not count
// against the suites' statistical budgets (0009 d15).
// Ref: tests/common/lobe_checks.h (the methods and their sources); 0005 Verification 1, 2, 5.
#include <doctest.h>

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "common/lobe_checks.h"
#include "common/stat.h"

namespace st = astroray::stat;
namespace lc = astroray::lobe_check;

namespace {

using ar::LobeEval;
using ar::LobeSample;
using ar::Real;
using ar::Real2;
using ar::Real3;
using ar::Spec;

constexpr double kPi = 3.14159265358979323846;
constexpr double kRho = 0.8;

// Lambertian reflectance of albedo kRho with cosine sampling: f cos / pdf = kRho exactly. The three
// faults of the harness's detection-power list are parameters: pdf_scale multiplies the reported
// density (the sampler is untouched), rot_deg turns every sampled direction about x, loss multiplies
// f (the energy that is lost) in sample and eval alike.
struct Lambert {
  double pdf_scale = 1.0, rot_deg = 0.0, loss = 1.0;
};

auto lobe_of(const Lambert& fault) {
  const auto f_of = [fault]() {
    Spec f;
    for (int l = 0; l < 4; ++l) f.v[l] = Real(kRho / kPi * fault.loss);
    return f;
  };
  return lc::make_lobe(
      "lambert",
      [fault, f_of](Real3 wo, Real2 u) {
        LobeSample s{};
        if (!(wo.z > Real(0))) return s;
        const double r = std::sqrt(double(u.x)), phi = 2.0 * kPi * double(u.y), z = std::sqrt(1.0 - double(u.x));
        double x = r * std::cos(phi), y = r * std::sin(phi), zz = z;
        const double a = fault.rot_deg * kPi / 180.0, ca = std::cos(a), sa = std::sin(a);
        const double y2 = y * ca - zz * sa, z2 = y * sa + zz * ca;
        s.wi = Real3{Real(x), Real(y2), Real(z2)};
        s.f = f_of();
        s.pdf = Real(z / kPi);
        s.flags = ar::LOBE_REFLECTION | ar::LOBE_DIFFUSE;
        return s;
      },
      [fault, f_of](Real3 wo, Real3 wi) {
        LobeEval e{};
        if (!(wo.z > Real(0)) || !(wi.z > Real(0))) return e;
        e.f = f_of();
        e.pdf = Real(double(wi.z) / kPi * fault.pdf_scale);
        return e;
      },
      [fault](Real3 wo, Real3 wi) {
        return (wo.z > Real(0) && wi.z > Real(0)) ? Real(double(wi.z) / kPi * fault.pdf_scale) : Real(0);
      });
}

lc::Chi2Opts chi2_opts(uint64_t seed) {
  lc::Chi2Opts o;
  o.sub = 12;
  o.samples_per_cell = 1000.0;  // the sphere has twice the cells of the hemisphere it uses
  o.seed = seed;
  return o;
}

const Real3 kWo = lc::dir_from(0.6, 0.7);

st::Chi2Result chi2_of(const st::Run& run, const Lambert& fault, uint64_t seed) {
  return lc::chi2_sphere(run, lobe_of(fault), kWo, chi2_opts(seed)).res;
}

}  // namespace

TEST_SUITE("fast") {
  TEST_CASE("lobe_harness/furnace band rejects an energy loss and a non-finite pdf") {
    constexpr int64_t kN = 20000;
    const auto gen = [] { return lc::RandomUniforms{lc::Rng{7}}; };
    // The right lobe: E = rho, in the band of Verification 1 around its albedo.
    const lc::Furnace good = lc::furnace(lobe_of({}), kWo, kN, gen());
    CHECK(lc::in_band(good, kRho * 0.99, kRho * 1.002));
    // 2 % of the energy lost: outside that band on every lane.
    const lc::Furnace lossy = lc::furnace(lobe_of({1.0, 0.0, 0.98}), kWo, kN, gen());
    CHECK(!lc::in_band(lossy, kRho * 0.99, kRho * 1.002));
    // A non-finite pdf is never skipped: the mean is NaN, outside every band.
    const auto nan_lobe = lc::make_lobe(
        "nan", [](Real3, Real2) { LobeSample s{}; s.pdf = Real(std::nan("")); s.wi = Real3{Real(0), Real(0), Real(1)}; return s; },
        [](Real3, Real3) { return LobeEval{}; }, [](Real3, Real3) { return Real(0); });
    const lc::Furnace bad = lc::furnace(nan_lobe, kWo, 16, gen());
    CHECK(bad.nonfinite == 16);
    CHECK(!lc::in_band(bad, 0.0, 2.0));
  }

  TEST_CASE("lobe_harness/pdf integral against the dead fraction") {
    // eval's density 2 % high: the integral is 1.02 against 1 and is outside 1e-3.
    const double ok = lc::pdf_integral(lobe_of({}), kWo, lc::SolidAngle{64, 128});
    const double high = lc::pdf_integral(lobe_of({1.02, 0.0, 1.0}), kWo, lc::SolidAngle{64, 128});
    CHECK(std::fabs(ok - 1.0) < 1e-3);
    CHECK(std::fabs(high - 1.0) > 1e-2);
    // The comparison with the dead fraction of Verification 2: 1 minus the dead fraction, within 1e-3
    // plus 4 binomial standard errors.
    lc::Chi2Sphere c;
    c.n = 1e6;
    c.alive = 0.9;
    c.pdf_integral = 0.9005;
    CHECK(lc::pdf_matches_alive(c));
    c.pdf_integral = 0.9 + 1.2e-3 + 4.0 * std::sqrt(0.9 * 0.1 / 1e6);
    CHECK(!lc::pdf_matches_alive(c));
    c.pdf_integral = 0.918;
    CHECK(!lc::pdf_matches_alive(c));
  }

  TEST_CASE("lobe_harness/weight p99.9 against a reference") {
    // Identical lists give 0; a 2e-4 relative error is above the 1e-4 limit of Verification 5 and
    // shows in the p99.9 (not only the max); one outlier in a thousand does not.
    std::vector<double> ref(4 * 2000, 0.5), off(4 * 2000, 0.5 * (1.0 + 2e-4));
    CHECK(lc::weight_p999(ref, ref).p999 == 0.0);
    const lc::WeightError e = lc::weight_p999(off, ref);
    CHECK(e.p999 > 1e-4);
    CHECK(e.p999 < 3e-4);
    std::vector<double> one_bad = ref;
    one_bad[0] = 5.0;
    const lc::WeightError o = lc::weight_p999(one_bad, ref);
    CHECK(o.max > 1.0);
    CHECK(o.p999 == 0.0);
  }
}

TEST_SUITE("full") {
  TEST_CASE("lobe_harness/a pdf off by two percent is rejected") {
    st::Family fam("lobe_harness pdf", 4);
    const st::Chi2Result r = chi2_of(st::begin("lobe_harness/a pdf off by two percent is rejected", fam), {1.02, 0.0, 1.0}, 11);
    std::printf("lobe_harness pdf x1.02: chi2 %.1f dof %d p %.3g\n", r.chi2, r.dof, r.p);
    CHECK(!r.pass);
    CHECK(r.p < 1e-6);
  }

  TEST_CASE("lobe_harness/a rotated sampler is rejected") {
    st::Family fam("lobe_harness rot", 4);
    const st::Chi2Result r = chi2_of(st::begin("lobe_harness/a rotated sampler is rejected", fam), {1.0, 2.0, 1.0}, 12);
    std::printf("lobe_harness rotated 2 deg: chi2 %.1f dof %d p %.3g\n", r.chi2, r.dof, r.p);
    CHECK(!r.pass);
  }

  TEST_CASE("lobe_harness/a lobe that loses two percent of its energy is rejected") {
    st::Family fam("lobe_harness loss", 4);
    const st::Run run = st::begin("lobe_harness/a lobe that loses two percent of its energy is rejected", fam);
    const lc::Furnace f = lc::furnace(lobe_of({1.0, 0.0, 0.98}), kWo, 20000, lc::RandomUniforms{lc::Rng{13}}, true);
    // The z-test against the albedo: this estimator has no variance, so a 2 % deficit is infinitely many sigma.
    const double truth[4] = {kRho, kRho, kRho, kRho};
    st::EnergyResult res[4];
    lc::energy(run, f, truth, res);
    for (int l = 0; l < 4; ++l) CHECK(!res[l].pass);
    CHECK(!lc::in_band(f, kRho * 0.99, kRho * 1.002));
  }

  TEST_CASE("lobe_harness/a correct Lambertian passes 50 seeds within the family alpha") {
    // 50 independent chi-squared runs counted against a family of m = 50: each at the Sidak alpha
    // of 0.01 over 50 tests, so a correct sampler is rejected in at most 1 % of such batches.
    st::Family fam("lobe_harness seeds", 50);
    int rejected = 0;
    for (int i = 0; i < 50; ++i) {
      const uint64_t seed = st::mix_bits(0x1A3Bu + uint64_t(i));
      const st::Run run{"lobe_harness/50 seeds", seed, &fam};
      if (!chi2_of(run, {}, seed).pass) ++rejected;
    }
    std::printf("lobe_harness: %d of 50 seeds rejected a correct Lambertian at per-test alpha %.2e\n", rejected, fam.alpha());
    CHECK(fam.count() == 50);
    CHECK(rejected == 0);
  }
}
