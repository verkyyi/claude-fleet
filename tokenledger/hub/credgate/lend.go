package credgate

import "github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"

// What a caller that does not sign for people may lease (§6.1): only the
// sources its record lends it.

// SourceNotLent is the lender's refusal of an account the caller's record
// does not list.
const SourceNotLent = "source_not_lent"

// LentSource is one entry of a caller's Sources: "<owner>/<provider>/<account>",
// the account "*" for every account of that owner and provider.
func LentSource(owner, provider, account string) string {
	return owner + "/" + provider + "/" + account
}

// Lends says whether c's record lends the account.
func Lends(c *corestore.Caller, owner, provider, account string) bool {
	for _, s := range c.Sources {
		if s == LentSource(owner, provider, account) || s == LentSource(owner, provider, "*") {
			return true
		}
	}
	return false
}
