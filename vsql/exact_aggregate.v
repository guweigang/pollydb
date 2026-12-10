module vsql

import math.big

fn builtin_aggregate_for_type(name string, input Type) ?Func {
	if name == 'COUNT' {
		return Func{name, [input], true, func_count, new_type('INTEGER', 0, 0)}
	}
	if input.typ !in [.is_decimal, .is_numeric, .is_smallint, .is_integer, .is_bigint] {
		return none
	}
	match name {
		'MIN', 'MAX' {
			return Func{
				name:        name
				arg_types:   [input]
				is_agg:      true
				return_type: input
				func:        fn [name, input] (values []Value) !Value {
					return exact_extreme(values, input, name == 'MAX')
				}
			}
		}
		'SUM', 'AVG' {
			average := name == 'AVG'
			scale := if !average {
				input.scale
			} else if input.scale <= max_fixed_point_scale - 16 {
				input.scale + 16
			} else {
				max_fixed_point_scale
			}
			result := new_type('NUMERIC', 0, scale)
			return Func{
				name:        name
				arg_types:   [input]
				is_agg:      true
				return_type: result
				func:        fn [result, average] (values []Value) !Value {
					return exact_sum_or_average(values, result, average)
				}
			}
		}
		else { return none }
	}
}

fn aggregate_null(typ Type) Value {
	mut value := new_null_value(typ.typ)
	value.typ = typ
	return value
}

fn exact_extreme(values []Value, typ Type, maximum bool) !Value {
	mut best := aggregate_null(typ)
	mut best_number := new_numeric(typ, big.zero_int, big.one_int)
	for value in values {
		if value.is_null {
			continue
		}
		number := value.as_numeric()!
		// Normalize zero before comparing denominators.
		candidate := if number.is_zero() {
			new_numeric(typ, big.zero_int, big.one_int)
		} else {
			number
		}
		cmp := candidate.compare(best_number)
		if best.is_null || (maximum && cmp == .is_greater) || (!maximum && cmp == .is_less) {
			best = value
			best_number = candidate
		}
	}
	return best
}

fn exact_sum_or_average(values []Value, typ Type, average bool) !Value {
	mut count := 0
	mut numerator := big.zero_int
	mut denominator := big.one_int
	for value in values {
		if value.is_null {
			continue
		}
		count++
		number := value.as_numeric()!
		if number.numerator == big.zero_int {
			continue
		}
		if number.denominator == denominator {
			numerator += number.numerator
		} else {
			common := denominator.gcd(number.denominator)
			scale := number.denominator / common
			numerator = numerator * scale + number.numerator * (denominator / common)
			denominator *= scale
		}
	}
	if count == 0 {
		return aggregate_null(typ)
	}
	if average {
		denominator *= big.integer_from_int(count)
	}
	return new_numeric_value_from_numeric(new_numeric(typ, numerator, denominator))
}
