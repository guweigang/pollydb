// lexer.v contains the lexer (tokenizer) that convert a SQL string into tokens
// to be read by the parser.v

module vsql

// YYSym allows for every possible type that needs to pass through $$ rules in
// the grammar. If V ever supports some kind of "any" type this would be a
// little easier.
type YYSym = AggregateFunction
	| AggregateFunctionCount
	| AlterSequenceGeneratorStatement
	| BetweenPredicate
	| BooleanPredicand
	| BooleanPrimary
	| BooleanTerm
	| BooleanTest
	| BooleanValueExpression
	| CaseExpression
	| CaseArm
	| []CaseArm
	| CastOperand
	| CastSpecification
	| CharacterLikePredicate
	| CharacterPrimary
	| CharacterSubstringFunction
	| CharacterValueExpression
	| CharacterValueFunction
	| Column
	| ColumnModifier
	| ColumnDefault
	| DefaultSpecification
	| []ColumnModifier
	| TableConstraint
	| CommonValueExpression
	| ComparisonPredicate
	| CommonTableExpression
	| []CommonTableExpression
	| ComparisonPredicatePart2
	| Concatenation
	| ContextuallyTypedRowValueConstructor
	| ContextuallyTypedRowValueConstructorElement
	| Correlation
	| CurrentDate
	| CurrentTime
	| CurrentTimestamp
	| DatetimePrimary
	| DatetimeValueFunction
	| DerivedColumn
	| ExplicitRowValueConstructor
	| ExistsPredicate
	| GeneralValueSpecification
	| Identifier
	| IdentifierChain
	| InPredicate
	| InsertStatement
	| MergeClause
	| []MergeClause
	| InsertConflictClause
	| InsertConflict
	| LocalTime
	| LocalTimestamp
	| NextValueExpression
	| NonparenthesizedValueExpressionPrimary
	| NullPredicate
	| NullOrder
	| NullSpecification
	| NumericPrimary
	| NumericValueExpression
	| ParenthesizedValueExpression
	| Predicate
	| QualifiedAsteriskExpr
	| QualifiedJoin
	| QueryExpression
	| QuerySpecification
	| RoutineInvocation
	| RowLockClause
	| RowLockWait
	| ReturningClause
	| RowValueConstructor
	| RowValueConstructorPredicand
	| SelectList
	| SequenceGeneratorDefinition
	| SequenceGeneratorIncrementByOption
	| SequenceGeneratorMaxvalueOption
	| SequenceGeneratorMinvalueOption
	| SequenceGeneratorOption
	| SequenceGeneratorRestartOption
	| SequenceGeneratorStartWithOption
	| SetSchemaStatement
	| SimilarPredicate
	| SimpleTable
	| SortSpecification
	| Stmt
	| Table
	| TableElement
	| TableExpression
	| TablePrimary
	| TableReference
	| Term
	| TransactionIsolationLevel
	| TransactionModes
	| TrimFunction
	| Type
	| UniqueConstraintDefinition
	| UpdateSource
	| Value
	| ValueExpression
	| ValueExpressionPrimary
	| ValueSpecification
	| []ContextuallyTypedRowValueConstructor
	| []ContextuallyTypedRowValueConstructorElement
	| []DerivedColumn
	| []Identifier
	| []RowValueConstructor
	| []SequenceGeneratorOption
	| []SortSpecification
	| []TableElement
	| []ValueExpression
	| WindowFunction
	| WindowSpecification
	| bool
	| map[string]UpdateSource
	| string

// YYSymType is the yacc internal type for the stack that contains the symbols
// to reduce (pass to the code). The only requirement here is that `yys` is
// included as it contains the position of the token.
struct YYSymType {
mut:
	v   YYSym
	yys int
}

struct Lexer {
mut:
	tokens []Token
	pos    int
}

fn (mut l Lexer) lex(mut lval YYSymType) int {
	if l.pos >= l.tokens.len {
		return 0
	}

	tok := l.tokens[l.pos]
	l.pos++
	unsafe {
		*lval = tok.to_yy_sym()
	}
	return tok.token
}

fn (mut l Lexer) error(s string) ! {
	return sqlstate_42601(cleanup_yacc_error(s))
}

fn cleanup_yacc_error(s string) string {
	mut msg := s

	msg = msg.replace('OPERATOR_COMMA', '","')
	msg = msg.replace('OPERATOR_RIGHT_PAREN', '")"')
	msg = msg.replace('OPERATOR_DOUBLE_PIPE', '"||"')
	msg = msg.replace('OPERATOR_DOUBLE_COLON', '"::"')
	msg = msg.replace('OPERATOR_DOUBLE_ARROW', '"->>"')
	msg = msg.replace('OPERATOR_ARROW', '"->"')
	msg = msg.replace('OPERATOR_HASH_ARROW', '"#>"')
	msg = msg.replace('OPERATOR_HASH_MINUS', '"#-"')
	msg = msg.replace('OPERATOR_QUESTION', '"?"')
	msg = msg.replace('OPERATOR_LEFT_BRACKET', '"["')
	msg = msg.replace('OPERATOR_RIGHT_BRACKET', '"]"')
	msg = msg.replace('OPERATOR_NOT_REGEX', '"!~"')
	msg = msg.replace('OPERATOR_REGEX', '"~"')
	msg = msg.replace('OPERATOR_PLUS', '"+"')
	msg = msg.replace('OPERATOR_MINUS', '"-"')
	msg = msg.replace('OPERATOR_SEMICOLON', '";"')
	msg = msg.replace('OPERATOR_EQUALS', '"="')
	msg = msg.replace('OPERATOR_LEFT_PAREN', '"("')
	msg = msg.replace('OPERATOR_ASTERISK', '"*"')
	msg = msg.replace('OPERATOR_PERIOD', '"."')
	msg = msg.replace('OPERATOR_SOLIDUS', '"/"')
	msg = msg.replace('OPERATOR_COLON', '":"')
	msg = msg.replace('OPERATOR_LESS_THAN', '"<"')
	msg = msg.replace('OPERATOR_GREATER_THAN', '">"')
	msg = msg.replace('OPERATOR_NOT_EQUALS', '"<>"')
	msg = msg.replace('OPERATOR_GREATER_EQUALS', '">="')
	msg = msg.replace('OPERATOR_LESS_EQUALS', '"<="')
	msg = msg.replace('OPERATOR_PERIOD_ASTERISK', '"." "*"')
	msg = msg.replace('OPERATOR_LEFT_PAREN_ASTERISK', '"(" "*"')

	msg = msg.replace('LITERAL_IDENTIFIER', 'identifier')
	msg = msg.replace('LITERAL_STRING', 'string')
	msg = msg.replace('LITERAL_NUMBER', 'number')

	return msg['syntax error: '.len..]
}

type TokenValue = IdentifierChain | &Value | string

struct TokenSym {
	v TokenValue
}

struct Token {
	token   int
	has_sym bool
	sym     TokenSym
	end     int
}

fn (tok Token) to_yy_sym() YYSymType {
	if !tok.has_sym {
		return YYSymType{}
	}
	v := tok.sym.v
	return match v {
		IdentifierChain { YYSymType{ v: v } }
		&Value { YYSymType{ v: *v } }
		string { YYSymType{ v: v } }
	}
}

fn token_empty(token int, end int) Token {
	return Token{ token: token, end: end }
}

fn token_str(token int, s string, end int) Token {
	return Token{ token: token, has_sym: true, sym: TokenSym{ v: s }, end: end }
}

fn token_ident(token int, identifier string, end int) Token {
	return Token{ token: token, has_sym: true, sym: TokenSym{ v: IdentifierChain{ identifier: identifier } }, end: end }
}

fn token_val(token int, val Value, end int) Token {
	boxed := &Value{ ...val }
	return Token{ token: token, has_sym: true, sym: TokenSym{ v: boxed }, end: end }
}

const sql_multi_operators = {
	'<>': token_operator_not_equals
	'!=': token_operator_not_equals
	'>=': token_operator_greater_equals
	'<=': token_operator_less_equals
	'||': token_operator_double_pipe
	'!~': token_operator_not_regex
	'::': token_operator_double_colon
	'->': token_operator_arrow
	'#>': token_operator_hash_arrow
	'#-': token_operator_hash_minus
}

const sql_single_operators = {
	`(`: token_operator_left_paren
	`)`: token_operator_right_paren
	`[`: token_operator_left_bracket
	`]`: token_operator_right_bracket
	`?`: token_operator_question
	`*`: token_operator_asterisk
	`+`: token_operator_plus
	`,`: token_operator_comma
	`-`: token_operator_minus
	`/`: token_operator_solidus
	`;`: token_operator_semicolon
	`<`: token_operator_less_than
	`=`: token_operator_equals
	`>`: token_operator_greater_than
	`.`: token_operator_period
	`:`: token_operator_colon
	`~`: token_operator_regex
}

fn tokenize(sql_stmt string) ![]Token {
	tokens, _ := tokenize_sql(sql_stmt, false, false)!
	return tokens
}

fn tokenize_sql(sql_stmt string, pg_parameters bool, pg_identifiers bool) !([]Token, int) {
	mut parameter_count := 0
	mut tokens := []Token{}
	cs := sql_stmt.trim(';').runes()
	mut i := 0

	for i < cs.len {
		if i + 1 < cs.len && cs[i] == `-` && cs[i + 1] == `-` {
			for i < cs.len && cs[i] != `\n` {
				i++
			}
			continue
		}
		if i + 1 < cs.len && cs[i] == `/` && cs[i + 1] == `*` {
			i += 2
			for i + 1 < cs.len && !(cs[i] == `*` && cs[i + 1] == `/`) {
				i++
			}
			if i + 1 >= cs.len {
				return sqlstate_42601('unterminated comment')
			}
			i += 2
			continue
		}
		// Numbers
		if cs[i] >= `0` && cs[i] <= `9` {
			mut word := ''
			for i < cs.len && cs[i] >= `0` && cs[i] <= `9` {
				word += '${cs[i]}'
				i++
			}
			tokens << token_str(token_literal_number, word, i)

			// There is a special case for approximate numbers where 'E' is considered
			// a separate token in the SQL BNF. However, "e2" should not be treated as
			// two tokens, but rather we need to catch this case only when with a
			// number token.
			if i < cs.len && (cs[i] == `e` || cs[i] == `E`) {
				tokens << token_empty(token_e, i + 1)
				i++
			}

			unsafe {
				goto next
			}
		}

		// Binary string literals contain pairs of hexadecimal digits.
		if i + 1 < cs.len && cs[i] in [`x`, `X`] && cs[i + 1] == `'` {
			digits, next := read_delimited_sql(cs, i + 1, `'`)!
			i = next
			tokens << token_val(token_literal_string, blob_from_hex(digits)!, i)
			continue
		}
		// Strings and delimited identifiers use doubled delimiters to escape.
		if i + 1 < cs.len && cs[i] in [`e`, `E`] && cs[i + 1] == `'` {
			word, next := read_sql_escape_string(cs, i + 1)!
			i = next
			tokens << token_val(token_literal_string, Value{ ...new_character_value(word), pg_unknown_literal: pg_identifiers }, i)
			continue
		}
		if cs[i] == `'` {
			word, next := read_delimited_sql(cs, i, `'`)!
			i = next
			tokens << token_val(token_literal_string, Value{ ...new_character_value(word), pg_unknown_literal: pg_identifiers }, i)
			continue
		}
		if cs[i] == `"` {
			word, next := read_delimited_sql(cs, i, `"`)!
			i = next
			identifier := word.replace('"', '""')
			tokens << token_ident(token_literal_identifier, '"${identifier}"', i)
			continue
		}

		if pg_parameters && cs[i] == `$` {
			i++
			start := i
			for i < cs.len && cs[i] >= `0` && cs[i] <= `9` {
				i++
			}
			number := cs[start..i].string()
			position := number.int()
			if position < 1 || position > 65535 || position.str() != number {
				return sqlstate_42601('invalid PostgreSQL parameter $${number}')
			}
			if position > parameter_count {
				parameter_count = position
			}
			tokens << token_empty(token_operator_colon, start)
			tokens << token_ident(token_literal_identifier, pg_parameter_name(position), i)
			continue
		}

		// 3-char operators (must precede 2-char operators like ->)
		if i + 2 < cs.len && cs[i] == `-` && cs[i + 1] == `>` && cs[i + 2] == `>` {
			tokens << token_str(token_operator_double_arrow, '->>', i + 3)
			i += 3
			unsafe {
				goto next
			}
		}

		// Operators
		for op, tk in sql_multi_operators {
			if i < cs.len - 1 && cs[i] == op[0] && cs[i + 1] == op[1] {
				tokens << token_str(tk, if op == '!=' { '<>' } else { op }, i + 2)
				i += 2
				unsafe {
					goto next
				}
			}
		}

		if tk := sql_single_operators[cs[i]] {
			tokens << token_str(tk, cs[i].str(), i + 1)
			i++
			unsafe {
				goto next
			}
		}

		// Keyword or regular identifier
		mut word := ''
		mut is_not_first := false
		for i < cs.len && (is_identifier_char(cs[i], is_not_first)
			|| (pg_identifiers && (cs[i] >= 128 || (cs[i] == `$` && is_not_first)))) {
			word += '${cs[i]}'
			i++
			is_not_first = true
		}

		if word == '' {
			i++
			continue
		}

		upper_word := word.to_upper()
		mut found := false
		is_exponent_e := upper_word == 'E' && ((tokens.len >= 1
			&& tokens[tokens.len - 1].token == token_literal_number) || (tokens.len >= 2
			&& tokens[tokens.len - 1].token == token_operator_period
			&& tokens[tokens.len - 2].token == token_literal_number))
		if upper_word != 'E' || is_exponent_e {
			for tok_pos, tok_name in yy_toknames {
				if tok_name == upper_word {
					tok_number := tok_pos + 57343
					token := if pg_identifiers && tok_number == token_returning {
						token_pg_returning
					} else {
						tok_number
					}
					tokens << token_str(token, upper_word, i)
					found = true
					break
				}
			}
		}

		if !found {
			tokens << token_ident(token_literal_identifier, word, i)
		}

		next:
		length, new_token := tail_substitution(tokens)
		if length > 0 {
			tokens.trim(tokens.len - length)
			tokens << token_empty(new_token, i)
		}
	}

	// Retain the spelling of CHECK expressions so catalog replay preserves
	// quoted values, temporal literals, and the original operator precedence.
	for n, tok in tokens {
		if tok.token == token_check && n + 1 < tokens.len
			&& tokens[n + 1].token == token_operator_left_paren {
			tokens[n] = token_str(tok.token, check_source(tokens, cs, n + 1), tok.end)
		}
	}
	return pg_builtin_aggregate_tokens(tokens), parameter_count
}

// PostgreSQL allows a pg_catalog qualifier on built-in aggregate syntax.
// Keep ordinary qualified names and custom schema functions untouched.
fn pg_builtin_aggregate_tokens(tokens []Token) []Token {
	mut result := []Token{cap: tokens.len}
	mut i := 0
	for i < tokens.len {
		if i + 3 < tokens.len && (i == 0 || tokens[i - 1].token != token_operator_period)
			&& tokens[i + 1].token == token_operator_period
			&& tokens[i + 2].token in [token_count, token_avg, token_min, token_max, token_sum]
			&& tokens[i + 3].token in [token_operator_left_paren, token_operator_left_paren_asterisk]
			&& tokens[i].sym.v is IdentifierChain {
				name := (tokens[i].sym.v as IdentifierChain).identifier
				if name.to_lower() == 'pg_catalog' || name == '"pg_catalog"' {
					i += 2
				}
		}
		result << tokens[i]
		i++
	}
	return result
}

fn check_source(tokens []Token, source []rune, start int) string {
	mut depth := 1
	for token in tokens[start + 1..] {
		match token.token {
			token_operator_left_paren { depth++ }
			token_operator_right_paren { depth-- }
			else {}
		}
		if depth == 0 {
			return source[tokens[start].end..token.end - 1].string()
		}
	}
	return ''
}

fn read_delimited_sql(chars []rune, start int, delimiter rune) !(string, int) {
	mut word := []rune{}
	mut i := start + 1
	for i < chars.len {
		if chars[i] == delimiter {
			i++
			if i == chars.len || chars[i] != delimiter {
				return word.string(), i
			}
		}
		word << chars[i]
		i++
	}
	return sqlstate_42601('unterminated quoted SQL value')
}

@[inline]
fn is_identifier_char(c rune, is_not_first bool) bool {
	yes := (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || c == `_`

	if is_not_first {
		return yes || (c >= `0` && c <= `9`)
	}

	return yes
}

fn tail_substitution(tokens []Token) (int, int) {
	len := tokens.len

	if len >= 2 && tokens[len - 1].token == token_exists {
		if database_keyword(tokens[len - 2], 'IF') {
			return 2, token_if_exists
		}
		if len >= 3 && tokens[len - 2].token == token_not
			&& database_keyword(tokens[len - 3], 'IF') {
			return 3, token_if_not_exists
		}
	}

	if len >= 3 && tokens[len - 1].token == token_from && tokens[len - 2].token == token_distinct {
		if tokens[len - 3].token == token_is {
			return 3, token_is_distinct_from
		}
		if len >= 4 && tokens[len - 3].token == token_not && tokens[len - 4].token == token_is {
			return 4, token_is_not_distinct_from
		}
	}

	if len > 2 && tokens[len - 2].token == token_operator_period
		&& tokens[len - 1].token == token_operator_asterisk {
		return 2, token_operator_period_asterisk
	}
	if len > 2 && tokens[len - 2].token == token_operator_left_paren
		&& tokens[len - 1].token == token_operator_asterisk {
		return 2, token_operator_left_paren_asterisk
	}
	if len > 2 && tokens[len - 2].token == token_is && tokens[len - 1].token == token_true {
		return 2, token_is_true
	}
	if len > 2 && tokens[len - 2].token == token_is && tokens[len - 1].token == token_false {
		return 2, token_is_false
	}
	if len > 2 && tokens[len - 2].token == token_is && tokens[len - 1].token == token_unknown {
		return 2, token_is_unknown
	}
	if len > 3 && tokens[len - 3].token == token_is && tokens[len - 2].token == token_not
		&& tokens[len - 1].token == token_true {
		return 3, token_is_not_true
	}
	if len > 3 && tokens[len - 3].token == token_is && tokens[len - 2].token == token_not
		&& tokens[len - 1].token == token_false {
		return 3, token_is_not_false
	}
	if len > 3 && tokens[len - 3].token == token_is && tokens[len - 2].token == token_not
		&& tokens[len - 1].token == token_unknown {
		return 3, token_is_not_unknown
	}

	if len >= 2 && tokens[len - 1].token == token_update && tokens[len - 2].token == token_for {
		return 2, token_for_update
	}
	if len >= 4 && tokens[len - 1].token == token_update && tokens[len - 2].token == token_key
		&& tokens[len - 3].token == token_no && tokens[len - 4].token == token_for {
		return 4, token_for_no_key_update
	}
	if len >= 2 && database_keyword(tokens[len - 1], 'SHARE') {
		if tokens[len - 2].token == token_for {
			return 2, token_for_share
		}
		if len >= 3 && tokens[len - 2].token == token_key && tokens[len - 3].token == token_for {
			return 3, token_for_key_share
		}
	}
	if len >= 2 && database_keyword(tokens[len - 1], 'NOWAIT')
		&& tokens[len - 2].token in [token_for_update, token_for_no_key_update, token_for_share, token_for_key_share] {
		return 1, token_nowait_clause
	}
	if len >= 3 && database_keyword(tokens[len - 1], 'LOCKED') && tokens[len - 2].token == token_skip
		&& tokens[len - 3].token in [token_for_update, token_for_no_key_update, token_for_share, token_for_key_share] {
		return 2, token_skip_locked_clause
	}

	return 0, 0
}

fn read_sql_escape_string(chars []rune, start int) !(string, int) {
	mut word := []rune{}
	mut i := start + 1
	for i < chars.len {
		ch := chars[i]
		i++
		if ch == `'` {
			if i == chars.len || chars[i] != `'` {
				return word.string(), i
			}
			i++
		}
		if ch == 92 {
			if i == chars.len {
				break
			}
			word << match chars[i] {
				`b` { rune(8) }
				`f` { rune(12) }
				`n` { `\n` }
				`r` { `\r` }
				`t` { `\t` }
				else { chars[i] }
			}
			i++
		} else {
			word << ch
		}
	}
	return sqlstate_42601('unterminated SQL escape string')
}
