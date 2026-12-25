// Templates, namespaces, lambdas, exceptions and much inlining. Written for these tests.
#include <algorithm>
#include <cstdio>
#include <map>
#include <memory>
#include <numeric>
#include <stdexcept>
#include <string>
#include <vector>

namespace geometry {
namespace {
struct Hidden {
    int depth(int n) { return n <= 0 ? 0 : 1 + depth(n - 2); }
};
}

class Shape {
public:
    explicit Shape(std::string n) : name_(std::move(n)) {}
    virtual ~Shape() = default;
    virtual double area() const = 0;
    const std::string &name() const { return name_; }

protected:
    std::string name_;
};

template <typename T>
class Box final : public Shape {
public:
    Box(T w, T h) : Shape("box"), w_(w), h_(h) {}
    double area() const override { return static_cast<double>(w_) * static_cast<double>(h_); }

private:
    T w_, h_;
};

class Circle final : public Shape {
public:
    explicit Circle(double r) : Shape("circle"), r_(r) {}
    double area() const override;

private:
    double r_;
};

double Circle::area() const { return 3.14159 * r_ * r_; }
}

template <typename It, typename F>
static long fold(It a, It b, F f)
{
    long total = 0;
    for (; a != b; ++a)
        total += f(*a);
    return total;
}

static long words(const std::vector<std::string> &list)
{
    std::map<std::string, int> count;
    for (const auto &w : list)
        ++count[w];
    return fold(count.begin(), count.end(), [](const auto &p) { return static_cast<long>(p.first.size()) * p.second; });
}

static int thrower(int n)
{
    std::string held = "held " + std::to_string(n);
    if (n % 3 == 0)
        throw std::runtime_error(held);
    return static_cast<int>(held.size());
}

int main(int argc, char **)
{
    std::vector<std::unique_ptr<geometry::Shape>> shapes;
    shapes.push_back(std::make_unique<geometry::Box<int>>(argc + 2, 4));
    shapes.push_back(std::make_unique<geometry::Box<float>>(1.5f, 4.0f));
    shapes.push_back(std::make_unique<geometry::Circle>(2.0));
    std::sort(shapes.begin(), shapes.end(), [](const auto &a, const auto &b) { return a->area() < b->area(); });
    double total = std::accumulate(shapes.begin(), shapes.end(), 0.0, [](double t, const auto &s) { return t + s->area(); });

    int caught = 0;
    for (int i = 0; i < 10; ++i) {
        try {
            caught += thrower(i);
        } catch (const std::exception &e) {
            caught -= static_cast<int>(std::string(e.what()).size());
        }
    }
    geometry::Hidden h;
    std::printf("%.2f %ld %d %d\n", total, words({"one", "two", "two", "three"}), caught, h.depth(argc + 9));
    return 0;
}
