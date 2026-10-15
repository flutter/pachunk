// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_FUNCTIONAL_BIND_H_
#define BASE_FUNCTIONAL_BIND_H_

#include <functional>
#include <tuple>
#include <utility>
#include "base/functional/callback.h"

namespace base {

template <typename T>
T* Unretained(T* ptr) {
  return ptr;
}

namespace internal {
template <typename F, typename... BoundArgs>
class BoundHelper {
 public:
  BoundHelper(F f, std::tuple<BoundArgs...> args)
      : f_(std::move(f)), args_(std::move(args)) {}

  template <typename... UnboundArgs>
  auto operator()(UnboundArgs&&... unbound_args) {
    return std::apply([&](auto&&... bound) {
      return std::invoke(f_, bound..., std::forward<UnboundArgs>(unbound_args)...);
    }, args_);
  }

  template <typename... UnboundArgs>
  auto operator()(UnboundArgs&&... unbound_args) const {
    return std::apply([&](const auto&... bound) {
      return std::invoke(f_, bound..., std::forward<UnboundArgs>(unbound_args)...);
    }, args_);
  }

 private:
  F f_;
  std::tuple<BoundArgs...> args_;
};
}  // namespace internal

template <typename F, typename... Args>
auto BindRepeating(F&& f, Args&&... args) {
  return internal::BoundHelper<std::decay_t<F>, std::decay_t<Args>...>(
      std::forward<F>(f), std::make_tuple(std::forward<Args>(args)...));
}

template <typename F, typename... Args>
auto BindOnce(F&& f, Args&&... args) {
  return internal::BoundHelper<std::decay_t<F>, std::decay_t<Args>...>(
      std::forward<F>(f), std::make_tuple(std::forward<Args>(args)...));
}

}  // namespace base

#endif  // BASE_FUNCTIONAL_BIND_H_
