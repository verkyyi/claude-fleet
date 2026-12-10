package credvault

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// Exchanger posts one sign-in's token request (an authorization_code
// exchange) for provider and returns the provider's status and body.
// encoding is control.OAuthRefresh.Encoding.
type Exchanger func(ctx context.Context, provider string, form map[string]string, encoding string) (int, []byte, error)

// SetupProbe asks the provider whether a Claude setup-token is good: nil,
// ErrTokenInvalid (the provider refused it), or any other error (it could
// not be asked — never read as a bad token).
type SetupProbe func(ctx context.Context, token string) error

// ErrTokenInvalid: the provider refused the token itself.
var ErrTokenInvalid = errors.New("the provider refused the token")

// DirectExchange posts from this process's own network to the provider's
// token endpoint (urls overrides one, for a fake provider).
func DirectExchange(urls map[string]string) Exchanger {
	client := &http.Client{Timeout: 20 * time.Second}
	return func(ctx context.Context, provider string, form map[string]string, encoding string) (int, []byte, error) {
		endpoint := urls[provider]
		if endpoint == "" {
			endpoint = control.OAuthTokenURL(provider)
		}
		if endpoint == "" {
			return 0, nil, fmt.Errorf("no token endpoint for %q", provider)
		}
		var body []byte
		ctype := "application/json"
		if encoding == control.OAuthEncodingForm {
			v := url.Values{}
			for k, x := range form {
				v.Set(k, x)
			}
			body, ctype = []byte(v.Encode()), "application/x-www-form-urlencoded"
		} else {
			body, _ = json.Marshal(form)
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
		if err != nil {
			return 0, nil, err
		}
		req.Header.Set("Content-Type", ctype)
		req.Header.Set("Accept", "application/json")
		resp, err := client.Do(req)
		if err != nil {
			return 0, nil, err
		}
		defer resp.Body.Close()
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, control.MaxOAuthRefreshBody))
		return resp.StatusCode, raw, nil
	}
}
