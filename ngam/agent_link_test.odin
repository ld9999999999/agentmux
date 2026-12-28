package ngam

import "core:testing"

@(private = "file")
fill_grid :: proc(cols: int, lines: []string) -> Agent_Link {
	l: Agent_Link
	agent_link_begin_frame(&l, cols, len(lines))
	for line, row in lines {
		col := 0
		for r in line {
			if col >= cols {
				break
			}
			agent_link_set_cell(&l, col, row, r)
			col += 1
		}
	}
	return l
}

@(test)
test_agent_link_user_example :: proc(t: ^testing.T) {
	lines := []string{
		"Standing kernel blackhole reconciler: Added csharp/OSys/NoirVpn/NoirVpnBlackholeRoutes.cs",
		"  and RouteProtocol.NoirVpnBlackhole (203) in csharp/Linux/Network/RouteTable.cs.",
	}
	l := fill_grid(100, lines)
	defer agent_link_destroy(&l)

	// First path on row 0.
	c1, ok1 := agent_link_at_cell(&l, 50, 0)
	testing.expect(t, ok1, "expected first path to be detected")
	testing.expect_value(t, c1.raw, "csharp/OSys/NoirVpn/NoirVpnBlackholeRoutes.cs")
	testing.expect_value(t, c1.start_row, 0)
	testing.expect_value(t, c1.start_col, 44)
	testing.expect_value(t, c1.end_row, 0)
	testing.expect_value(t, c1.end_col, 88)

	// Second path on row 1 with trailing sentence period.
	c2, ok2 := agent_link_at_cell(&l, 60, 1)
	testing.expect(t, ok2, "expected second path to be detected")
	testing.expect_value(t, c2.raw, "csharp/Linux/Network/RouteTable.cs")
	testing.expect_value(t, c2.start_row, 1)
	testing.expect_value(t, c2.start_col, 46)
	testing.expect_value(t, c2.end_row, 1)
	testing.expect_value(t, c2.end_col, 79) // excludes trailing '.' at col 80

	// Clicking on the trailing period itself should not match.
	_, ok_dot := agent_link_at_cell(&l, 80, 1)
	testing.expect(t, !ok_dot, "trailing period should not match")

	// Ordinary words, identifiers, and numbers should not match.
	_, ok_word := agent_link_at_cell(&l, 40, 0) // "Added"
	testing.expect(t, !ok_word, "word 'Added' should not match")
	_, ok_ident := agent_link_at_cell(&l, 15, 1) // "RouteProtocol.NoirVpnBlackhole"
	testing.expect(t, !ok_ident, "identifier RouteProtocol.NoirVpnBlackhole should not match")
	_, ok_num := agent_link_at_cell(&l, 39, 1) // "(203)"
	testing.expect(t, !ok_num, "number (203) should not match")
}

@(test)
test_agent_link_line_col_and_delimiters :: proc(t: ^testing.T) {
	lines := []string{
		"See `ngam/agent.odin:731:5` and (README.md:10-20) or https://example.com/a/b.cs",
	}
	l := fill_grid(100, lines)
	defer agent_link_destroy(&l)

	c1, ok1 := agent_link_at_cell(&l, 10, 0)
	testing.expect(t, ok1, "expected backtick-wrapped path:line:col")
	testing.expect_value(t, c1.raw, "ngam/agent.odin")
	testing.expect_value(t, c1.line, 731)
	testing.expect_value(t, c1.col_num, 5)

	c2, ok2 := agent_link_at_cell(&l, 36, 0)
	testing.expect(t, ok2, "expected paren-wrapped README.md:10-20")
	testing.expect_value(t, c2.raw, "README.md")
	testing.expect_value(t, c2.line, 10)
	testing.expect_value(t, c2.col_num, 0)

	_, ok3 := agent_link_at_cell(&l, 60, 0)
	testing.expect(t, !ok3, "URL should be rejected")
}

@(test)
test_agent_link_wrapped_rows :: proc(t: ^testing.T) {
	// 30-column terminal where a path wraps from row 0 onto row 1.
	lines := []string{
		"Added csharp/OSys/NoirVpn/Noir",
		"VpnBlackholeRoutes.cs in repo.",
	}
	l := fill_grid(30, lines)
	defer agent_link_destroy(&l)

	// Hovering on row 0 part of wrapped path.
	c1, ok1 := agent_link_at_cell(&l, 15, 0)
	testing.expect(t, ok1, "expected wrapped path from row 0")
	testing.expect_value(t, c1.raw, "csharp/OSys/NoirVpn/NoirVpnBlackholeRoutes.cs")
	testing.expect_value(t, c1.start_row, 0)
	testing.expect_value(t, c1.start_col, 6)
	testing.expect_value(t, c1.end_row, 1)
	testing.expect_value(t, c1.end_col, 20)

	// Hovering on row 1 part of wrapped path.
	c2, ok2 := agent_link_at_cell(&l, 5, 1)
	testing.expect(t, ok2, "expected wrapped path from row 1")
	testing.expect_value(t, c2.raw, "csharp/OSys/NoirVpn/NoirVpnBlackholeRoutes.cs")
	testing.expect_value(t, c2.start_row, 0)
	testing.expect_value(t, c2.start_col, 6)
	testing.expect_value(t, c2.end_row, 1)
	testing.expect_value(t, c2.end_col, 20)
}
