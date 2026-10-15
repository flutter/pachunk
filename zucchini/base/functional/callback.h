// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_FUNCTIONAL_CALLBACK_H_
#define BASE_FUNCTIONAL_CALLBACK_H_

#include <functional>
#include <utility>

namespace base {

template <typename R, typename... Args>
class CallbackHolder {
 public:
  CallbackHolder() = default;
  CallbackHolder(std::function<R(Args...)> f) : f_(std::move(f)) {}
  template <typename F, typename = std::enable_if_t<!std::is_same_v<std::decay_t<F>, CallbackHolder>>>
  CallbackHolder(F&& f) : f_(std::forward<F>(f)) {}

  R Run(Args... args) const { return f_(std::forward<Args>(args)...); }
  R operator()(Args... args) const { return f_(std::forward<Args>(args)...); }
  explicit operator bool() const { return static_cast<bool>(f_); }
  bool is_null() const { return !f_; }

 private:
  std::function<R(Args...)> f_;
};

template <typename Signature>
class RepeatingCallback;

template <typename R, typename... Args>
class RepeatingCallback<R(Args...)> : public CallbackHolder<R, Args...> {
 public:
  using CallbackHolder<R, Args...>::CallbackHolder;
};

template <typename Signature>
class OnceCallback;

template <typename R, typename... Args>
class OnceCallback<R(Args...)> : public CallbackHolder<R, Args...> {
 public:
  using CallbackHolder<R, Args...>::CallbackHolder;
};

using RepeatingClosure = RepeatingCallback<void()>;
using OnceClosure = OnceCallback<void()>;

}  // namespace base

#endif  // BASE_FUNCTIONAL_CALLBACK_H_
