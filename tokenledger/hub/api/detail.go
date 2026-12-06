package api

// A hub helper, not the credential core's: it lived in fleet_creds.go until
// CRED-GATEWAY.md P1 ② moved it out ahead of that file moving into the core.

// joinDetail is a · b, or whichever is set.
func joinDetail(a, b string) string {
	switch {
	case a == "":
		return b
	case b == "":
		return a
	}
	return a + " · " + b
}
