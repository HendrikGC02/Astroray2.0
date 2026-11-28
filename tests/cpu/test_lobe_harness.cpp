// SPDX-License-Identifier: Apache-2.0
// The detection power of tests/common/lobe_checks.h: a harness that cannot fail would hide every
// later lobe. A Lambertian is the reference; a Lambertian whose pdf is 2 % high, one that loses 2 % of
// its energy and a tilted cosine-power lobe whose sampler is turned by 2 degrees must each be rejected,
// and the correct ones must pass (50 seeds for the Lambertian). The checks run in local families sized
// as the gate's (m = 2000, per-test alpha 5.0e-6), or as stated: they are meant to fail, so they must
// not count against the suites' statistical budgets (0009 d15).
// Ref: tests/common/lobe_checks.h (the methods and their sources); 0005 Verification 1, 2, 5.
#include <doctest.h>

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <string>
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
constexpr int kGateM = 2000;  // the gate family's m (tools/budgets.toml)

// Lambertian reflectance of albedo kRho with cosine sampling: f cos / pdf = kRho exactly. The faults:
// pdf_scale multiplies the reported density (the sampler is untouched), loss multiplies f (the energy
// that is lost) in sample and eval alike.
struct Lambert {
  double pdf_scale = 1.0, loss = 1.0;
};

Spec flat(double v) {
  Spec f;
  for (int l = 0; l < 4; ++l) f.v[l] = Real(v);
  return f;
}

auto lobe_of(const Lambert& fault) {
  return lc::make_lobe(
      [fault](Real3 wo, Real2 u, Real) {
        LobeSample s{};
        if (!(wo.z > Real(0))) return s;
        const double r = std::sqrt(double(u.x)), phi = 2.0 * kPi * double(u.y), z = std::sqrt(1.0 - double(u.x));
        s.wi = Real3{Real(r * std::cos(phi)), Real(r * std::sin(phi)), Real(z)};
        s.f = flat(kRho / kPi * fault.loss);
        s.pdf = Real(z / kPi);
        s.flags = ar::LOBE_REFLECTION | ar::LOBE_DIFFUSE;
        return s;
      },
      [fault](Real3 wo, Real3 wi) {
        LobeEval e{};
        if (!(wo.z > Real(0)) || !(wi.z > Real(0))) return e;
        e.f = flat(kRho / kPi * fault.loss);
        e.pdf = Real(double(wi.z) / kPi * fault.pdf_scale);
        return e;
      },
      [fault](Real3 wo, Real3 wi) {
        return (wo.z > Real(0) && wi.z > Real(0)) ? Real(double(wi.z) / kPi * fault.pdf_scale) : Real(0);
      });
}

// A cosine-power lobe pdf = (k + 1) / (2 pi) cos^k(angle to its axis) on the upper hemisphere, the axis
// tilted 30 degrees from the normal, k = 8: not symmetric about the normal, and a 2 degree turn of the
// sampler's axis (toward the normal) stays inside the hemisphere, so only the statistic can see it.
constexpr double kTilt = 30.0 * kPi / 180.0;
constexpr double kK = 8.0;

auto phong_of(double sampler_turn_deg) {
  const auto axis_at = [](double t) { return lc::D3{std::sin(t), 0.0, std::cos(t)}; };
  return lc::make_lobe(
      [=](Real3 wo, Real2 u, Real) {
        LobeSample s{};
        if (!(wo.z > Real(0))) return s;
        const double t = kTilt - sampler_turn_deg * kPi / 180.0;
        const lc::D3 a = axis_at(t), e1{std::cos(t), 0.0, -std::sin(t)}, e2{0.0, 1.0, 0.0};
        const double ca = std::pow(double(u.x), 1.0 / (kK + 1.0)), sa = std::sqrt(1.0 - ca * ca), phi = 2.0 * kPi * double(u.y);
        const lc::D3 w{ca * a.x + sa * (std::cos(phi) * e1.x + std::sin(phi) * e2.x), ca * a.y + sa * (std::cos(phi) * e1.y + std::sin(phi) * e2.y),
                       ca * a.z + sa * (std::cos(phi) * e1.z + std::sin(phi) * e2.z)};
        if (!(w.z > 0.0)) return s;  // below the horizon: lost
        const lc::D3 a0 = axis_at(kTilt);
        s.wi = lc::to_real3(w);
        s.f = flat(1.0);
        s.pdf = Real((kK + 1.0) / (2.0 * kPi) * std::pow(std::fmax(0.0, lc::dot3(w, a0)), kK));
        s.flags = ar::LOBE_REFLECTION | ar::LOBE_GLOSSY;
        return s;
      },
      [=](Real3 wo, Real3 wi) {
        LobeEval e{};
        if (!(wo.z > Real(0)) || !(wi.z > Real(0))) return e;
        e.f = flat(1.0);
        e.pdf = Real((kK + 1.0) / (2.0 * kPi) * std::pow(std::fmax(0.0, lc::dot3(lc::to_d3(wi), axis_at(kTilt))), kK));
        return e;
      },
      [=](Real3 wo, Real3 wi) {
        if (!(wo.z > Real(0)) || !(wi.z > Real(0))) return Real(0);
        return Real((kK + 1.0) / (2.0 * kPi) * std::pow(std::fmax(0.0, lc::dot3(lc::to_d3(wi), axis_at(kTilt))), kK));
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

// A lobe that reports a bad pdf for every sample.
auto bad_pdf_lobe(double pdf) {
  return lc::make_lobe(
      [pdf](Real3, Real2, Real) {
        LobeSample s{};
        s.wi = Real3{Real(0), Real(0), Real(1)};
        s.f = flat(1.0);
        s.pdf = Real(pdf);
        return s;
      },
      [](Real3, Real3 wi) {
        LobeEval e{};
        e.pdf = wi.z > Real(0) ? Real(double(wi.z) / kPi) : Real(0);
        return e;
      },
      [](Real3, Real3 wi) { return wi.z > Real(0) ? Real(double(wi.z) / kPi) : Real(0); });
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
    const lc::Furnace lossy = lc::furnace(lobe_of({1.0, 0.98}), kWo, kN, gen());
    CHECK(!lc::in_band(lossy, kRho * 0.99, kRho * 1.002));
    // A non-finite pdf is never skipped: the mean is NaN, outside every band.
    const lc::Furnace bad = lc::furnace(bad_pdf_lobe(std::nan("")), kWo, 16, gen());
    CHECK(bad.nonfinite == 16);
    CHECK(!lc::in_band(bad, 0.0, 2.0));
    // A negative pdf is not "dead" either.
    CHECK(lc::furnace(bad_pdf_lobe(-1.0), kWo, 16, gen()).nonfinite == 16);
  }

  TEST_CASE("lobe_harness/a NaN or negative pdf fails the chi-squared and the dead fraction") {
    st::Family fam("lobe_harness nan", kGateM);
    const st::Run run = st::begin("lobe_harness/a NaN or negative pdf fails the chi-squared and the dead fraction", fam);
    for (double pdf : {std::nan(""), -1.0, std::numeric_limits<double>::infinity()}) {
      const lc::Chi2Sphere c = lc::chi2_sphere(run, bad_pdf_lobe(pdf), kWo, chi2_opts(3));
      CHECK(c.nonfinite > 0);
      CHECK(!c.res.pass);
      CHECK(c.res.message.find("NaN, infinite or negative pdf") != std::string::npos);
      const lc::Dead d = lc::dead_fraction(bad_pdf_lobe(pdf), kWo, 100, lc::RandomUniforms{lc::Rng{5}});
      CHECK(d.nonfinite == 100);
      CHECK(d.fraction == 0.0);
    }
    // A lobe with real dead samples (pdf exactly 0) is not a failure of this kind.
    const lc::Dead ok = lc::dead_fraction(bad_pdf_lobe(0.0), kWo, 100, lc::RandomUniforms{lc::Rng{5}});
    CHECK(ok.nonfinite == 0);
    CHECK(ok.fraction == 1.0);
  }

  TEST_CASE("lobe_harness/the furnace takes |cos| and a flux factor for transmission") {
    // A transmitted sample (wi.z < 0, flag set) of f = 1, pdf = 1/cos: weight |cos| f / pdf = cos^2.
    const auto trans = lc::make_lobe(
        [](Real3, Real2, Real) {
          LobeSample s{};
          s.wi = Real3{Real(0), Real(0), Real(-0.5)};
          s.f = flat(2.0);
          s.pdf = Real(1.0);
          s.flags = ar::LOBE_TRANSMISSION;
          return s;
        },
        [](Real3, Real3) { return LobeEval{}; }, [](Real3, Real3) { return Real(0); });
    const lc::Furnace f = lc::furnace(trans, kWo, 8, lc::RandomUniforms{lc::Rng{1}});
    CHECK(std::fabs(f.mean[0] - 1.0) < 1e-6);  // 2 * |-0.5| / 1
    const double eta = 1.5;
    const lc::Furnace g = lc::furnace(trans, kWo, 8, lc::RandomUniforms{lc::Rng{1}}, false,
                                      [eta](const LobeSample& s) { return (s.flags & ar::LOBE_TRANSMISSION) ? eta * eta : 1.0; });
    CHECK(std::fabs(g.mean[0] - 2.25) < 2.25e-6);  // flux = radiance x eta^2
    LobeSample s{};
    s.wi = Real3{Real(0), Real(0), Real(-0.25)};
    s.f = flat(1.0);
    s.pdf = Real(0.5);
    CHECK(ar::lobe_agree_weight(s).v[0] == Real(0.5));
  }

  TEST_CASE("lobe_harness/pdf integral against the dead fraction") {
    // eval's density 2 % high: the integral is 1.02 against 1 and is outside 1e-3.
    const double ok = lc::pdf_integral(lobe_of({}), kWo, lc::SolidAngle{64, 128});
    const double high = lc::pdf_integral(lobe_of({1.02, 1.0}), kWo, lc::SolidAngle{64, 128});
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
  // The gate's per-test alpha: a fault must be rejected at the threshold the lobes' own cases run at.
  const double kGateAlpha = st::sidak_alpha(st::kFamilyAlpha, kGateM);

  TEST_CASE("lobe_harness/a pdf off by two percent is rejected") {
    // A 2 % scale of the expected counts adds 0.02^2 N to the statistic (N = live samples), over the dof of
    // about 127 live cells at ires 8: with 4000 samples per cell (N about 1.0e6) that is about 410 + 127 =
    // 540 +- 16 against a critical value near 208 at the gate's alpha; the suites' usual 2000 per cell
    // would sit near 227 +- 26 and fail to reject about one run in four.
    st::Family fam("lobe_harness pdf", kGateM);
    const st::Run run = st::begin("lobe_harness/a pdf off by two percent is rejected", fam);
    lc::Chi2Opts o = chi2_opts(run.seed);
    o.samples_per_cell = 2000.0;  // the sphere has twice the cells of the hemisphere it uses: 4000 per live cell
    const st::Chi2Result r = lc::chi2_sphere(run, lobe_of({1.02, 1.0}), kWo, o).res;
    std::printf("lobe_harness pdf x1.02: seed %llu chi2 %.1f dof %d p %.3g (gate alpha %.2e)\n", (unsigned long long)run.seed, r.chi2, r.dof, r.p,
                kGateAlpha);
    CHECK(!r.pass);
    CHECK(r.p < kGateAlpha);
  }

  TEST_CASE("lobe_harness/a rotated sampler is rejected") {
    st::Family fam("lobe_harness rot", kGateM);
    const st::Run run = st::begin("lobe_harness/a rotated sampler is rejected", fam);
    // The control: the same lobe, sampler not turned, passes at the same alpha.
    const st::Chi2Result good = lc::chi2_sphere(run, phong_of(0.0), kWo, chi2_opts(run.seed)).res;
    CHECK_MESSAGE(good.pass, good.message);
    const st::Chi2Result r = lc::chi2_sphere(run, phong_of(2.0), kWo, chi2_opts(run.seed)).res;
    std::printf("lobe_harness rotated 2 deg: seed %llu control chi2 %.1f p %.3g; rotated chi2 %.1f dof %d p %.3g (gate alpha %.2e)\n",
                (unsigned long long)run.seed, good.chi2, good.p, r.chi2, r.dof, r.p, kGateAlpha);
    CHECK(!r.pass);
    // Caught by the statistic, not by a sample in a cell of zero expected count.
    CHECK(r.message.find("zero expected count") == std::string::npos);
    CHECK(r.dof > 1);
    CHECK(r.p < kGateAlpha);
  }

  TEST_CASE("lobe_harness/a lobe that loses two percent of its energy is rejected") {
    st::Family fam("lobe_harness loss", kGateM);
    const st::Run run = st::begin("lobe_harness/a lobe that loses two percent of its energy is rejected", fam);
    const lc::Furnace f = lc::furnace(lobe_of({1.0, 0.98}), kWo, 20000, lc::RandomUniforms{lc::Rng{run.seed}}, true);
    // The z-test against the albedo: this estimator has no variance, so a 2 % deficit is infinitely many sigma.
    const double truth[4] = {kRho, kRho, kRho, kRho};
    st::EnergyResult res[4];
    lc::energy(run, f, truth, res);
    std::printf("lobe_harness loss: seed %llu mean %.5f truth %.5f\n", (unsigned long long)run.seed, f.mean[0], kRho);
    for (int l = 0; l < 4; ++l) CHECK(!res[l].pass);
    CHECK(!lc::in_band(f, kRho * 0.99, kRho * 1.002));
  }

  TEST_CASE("lobe_harness/a correct Lambertian passes 50 seeds within the family alpha") {
    // 50 independent chi-squared runs counted against a local family of m = 50: each at the Sidak alpha
    // of 0.01 over 50 tests. The seeds are fixed, not the suite's rotating ones: this is a property test
    // of the harness (a correct sampler passes these 50), not a statistical gate, so it must not draw on
    // the full suite's error budget with a seed that changes per commit.
    const std::string name = "lobe_harness/a correct Lambertian passes 50 seeds within the family alpha";
    st::Family fam("lobe_harness seeds", 50);
    int rejected = 0;
    for (int i = 0; i < 50; ++i) {
      const uint64_t seed = st::mix_bits(0x1A3Bu + uint64_t(i));
      const st::Run run{name, seed, &fam};
      const st::Chi2Result r = lc::chi2_sphere(run, lobe_of({}), kWo, chi2_opts(seed)).res;
      if (!r.pass) {
        ++rejected;
        std::printf("lobe_harness: fixed seed %llu (run %d) rejected: %s\n", (unsigned long long)seed, i, r.message.c_str());
      }
    }
    std::printf("lobe_harness: %d of 50 fixed seeds rejected a correct Lambertian at per-test alpha %.2e\n", rejected, fam.alpha());
    CHECK(fam.count() == 50);
    CHECK(rejected == 0);
  }
}
