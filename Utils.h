// SPDX-FileCopyrightText: Estonian Information System Authority
// SPDX-License-Identifier: LGPL-2.1-or-later

#pragma once

#include <memory>

namespace {

template<auto D>
struct free_deleter
{
	template<class T>
	void operator()(T *p) const noexcept
	{
		D(p);
	}
};

template<auto F, typename T>
[[nodiscard]]
constexpr auto make_unique_ptr(T *t) noexcept
{
	return std::unique_ptr<T, free_deleter<F>>(t);
}

}
