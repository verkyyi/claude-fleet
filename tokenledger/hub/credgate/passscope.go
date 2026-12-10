package credgate

import "strings"

// PassScope names the live passes a remote core revokes in one call
// (Remote.RevokeScope): every pass (All), or those of Principals or on
// Machines — never one of Except's. A machine is compared by its first label,
// lower case, as the hub names a machine's policy document.
type PassScope struct {
	All        bool     `json:"all,omitempty"`
	Principals []string `json:"principals,omitempty"`
	Machines   []string `json:"machines,omitempty"`
	Except     []string `json:"except,omitempty"`
}

// Empty: the scope names no pass.
func (p PassScope) Empty() bool {
	return !p.All && len(p.Principals) == 0 && len(p.Machines) == 0
}

// Matches says whether a pass of principal on machine is in the scope.
func (p PassScope) Matches(principal, machine string) bool {
	for _, x := range p.Except {
		if x == principal {
			return false
		}
	}
	if p.All {
		return true
	}
	for _, x := range p.Principals {
		if x == principal {
			return true
		}
	}
	m := PassScopeMachine(machine)
	for _, x := range p.Machines {
		if m != "" && PassScopeMachine(x) == m {
			return true
		}
	}
	return false
}

// PassScopeMachine is a machine's name as a scope compares it.
func PassScopeMachine(m string) string {
	m, _, _ = strings.Cut(strings.TrimSpace(m), ".")
	return strings.ToLower(m)
}
