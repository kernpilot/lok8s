package kubehz

// api.go — the two curl shapes the bash used against the platform api and
// the Hetzner Cloud api, over net/http:
//
//	curl -fsSL …                  → fetch: a non-2xx (or a transport error)
//	                                 is a failure, the body is discarded;
//	curl -sSL -w $'\n%{http_code}' → fetchStatus: status + body, so a
//	                                 refused call surfaces with the api's
//	                                 own message.
//
// Tokens go into the Authorization header and nowhere else: not into debug
// lines, not into errors. Every caller asserts https:// on its base URL
// before reaching here (http::require_https), so a bearer never travels in
// clear.

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptrace"
	"regexp"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

type httpResult struct {
	Status int
	Body   []byte
	Header http.Header
	// RedirectHost is the host that the Location of a 3xx reply names
	// (redirectHost), or "". Only a call that follows no redirect
	// (requestNoRedirect) gets a 3xx back.
	RedirectHost string
}

// bearer wraps an Authorization value. The bash sent
// `Authorization: Bearer ${KUBEHZ_TOKEN:-}` — the header is present even
// when the token is empty — so the flag distinguishes "no header" from "an
// empty bearer".
type bearer struct {
	set   bool
	token string
}

func withBearer(token string) bearer { return bearer{set: true, token: token} }

// errHeaderControl is the refusal of request for a bearer with a control
// character (isControl). The text names no value.
var errHeaderControl = errors.New("a request header holds a control character: lo sends no request")

// request performs one call and returns status + body; err only for a
// transport failure (bash: curl's own non-zero exit).
//
// A bearer with a control character gets errHeaderControl, and no request
// is built. This is the second guard, after the check of each entry point
// (credentialOK), as http::curl_config is in the bash twin. It prints no
// line, so a quiet caller stays quiet. An empty bearer passes.
func (c *Context) request(ctx context.Context, method, url string, auth bearer, body []byte) (*httpResult, error) {
	return c.send(ctx, c.httpClient().Do, method, url, auth, body)
}

// requestNoRedirect is request that follows no redirect: a 3xx comes back
// as the result, with the host that its Location names (RedirectHost).
// Each call of the space API uses it (spaceAPI, spaceAPIQuiet,
// spaceKubeconfig, maintain), so the bearer goes to the api URL and to no
// other address, also not to another scheme or port of the same host
// (bash: kubehz::space_api_call runs curl without -L).
func (c *Context) requestNoRedirect(ctx context.Context, method, url string, auth bearer, body []byte) (*httpResult, error) {
	client := c.httpClient()
	ctx, cancel := clientDeadline(ctx, client)
	defer cancel()
	return c.send(ctx, roundTrip(client), method, url, auth, body)
}

// clientDeadline bounds ctx by client.Timeout when the client has one.
// RoundTrip does not apply the Timeout of http.Client; a deadline of the
// context bounds the body read of send too, as the Timeout does. The
// client of lo (httpClient) sets no Timeout (its transport bounds the
// wait for the headers) and no Jar, so RoundTrip loses no cookie either.
func clientDeadline(ctx context.Context, client *http.Client) (context.Context, context.CancelFunc) {
	if client.Timeout > 0 {
		return context.WithTimeout(ctx, client.Timeout)
	}
	return ctx, func() {}
}

// doFunc sends one request: http.Client.Do, or the RoundTrip of a
// transport (roundTrip).
type doFunc func(*http.Request) (*http.Response, error)

// roundTrip sends a request with the transport of client, without the
// redirect handling of http.Client, so a 3xx comes back as it is. A
// CheckRedirect that returns http.ErrUseLastResponse is not enough:
// http.Client parses the Location before CheckRedirect runs, and ends a
// reply whose Location does not parse as a transport error.
func roundTrip(client *http.Client) doFunc {
	if client.Transport != nil {
		return client.Transport.RoundTrip
	}
	return http.DefaultTransport.RoundTrip
}

// redirectSchemeRe is the scheme at the start of a Location;
// redirectHostRe is a host[:port] that a message shows: a DNS name or an
// IPv4 address in ASCII, or a bracketed host of hex digits, colons and
// dots, and a port of 1 to 5 digits (for the display only: [abc] and port
// 99999 pass).
var (
	redirectSchemeRe = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9+.-]*:`)
	redirectHostRe   = regexp.MustCompile(`^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*)(:[0-9]{1,5})?$`)
)

// redirectHost is the host (with its port) that the Location loc of a 3xx
// reply to reqURL names, for a message: the authority of an absolute or a
// scheme-relative Location, the one of reqURL for a relative one, up to
// the first /, ? or #. It is "" for a Location that is empty or has a
// scheme with no //, and for an authority over 260 bytes or not of the
// form of redirectHostRe: so a user part, a backslash, a space, a percent
// sign, a character outside ASCII or an empty port gives no host, and the
// message says "an unknown address". The header is read as it came,
// without the URL parser, so that the bash twin (kubehz::redirect_host)
// gives the same host.
func redirectHost(reqURL, loc string) string {
	var auth string
	switch m := redirectSchemeRe.FindString(loc); {
	case loc == "":
		return ""
	case m != "":
		if !strings.HasPrefix(loc[len(m):], "//") {
			return ""
		}
		auth = loc[len(m)+2:]
	case strings.HasPrefix(loc, "//"):
		auth = loc[2:]
	default:
		_, auth, _ = strings.Cut(reqURL, "://")
	}
	if i := strings.IndexAny(auth, "/?#"); i >= 0 {
		auth = auth[:i]
	}
	if len(auth) > 260 || !redirectHostRe.MatchString(auth) {
		return ""
	}
	return auth
}

// send is request with the given doFunc. It holds the guard of the bearer
// (errHeaderControl), so each variant of request has it.
func (c *Context) send(ctx context.Context, do doFunc, method, url string, auth bearer, body []byte) (*httpResult, error) {
	if auth.set && hasControl(auth.token) {
		return nil, errHeaderControl
	}
	var rd io.Reader
	if body != nil {
		rd = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, url, rd)
	if err != nil {
		return nil, err
	}
	if auth.set {
		req.Header.Set("Authorization", "Bearer "+auth.token)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := do(req)
	if err != nil {
		return nil, err
	}
	defer func() { _ = resp.Body.Close() }()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	res := &httpResult{Status: resp.StatusCode, Body: raw, Header: resp.Header}
	if resp.StatusCode/100 == 3 {
		res.RedirectHost = redirectHost(url, resp.Header.Get("Location"))
	}
	return res, nil
}

// requestSent is request, plus whether the request left this machine: the
// transport wrote its headers to the connection (httptrace WroteHeaders). A
// transport error before that point (DNS, connect, the TLS handshake) sent
// nothing. After it, possibly the server acted on the request although no
// answer came back. The bash twin reads the same from the curl exit code
// (node::maintain). A refusal of request (errHeaderControl) sent nothing.
func (c *Context) requestSent(ctx context.Context, method, url string, auth bearer, body []byte) (*httpResult, bool, error) {
	return c.sendTraced(ctx, c.httpClient().Do, method, url, auth, body)
}

// requestSentNoRedirect is requestSent that follows no redirect
// (requestNoRedirect). maintain uses it.
func (c *Context) requestSentNoRedirect(ctx context.Context, method, url string, auth bearer, body []byte) (*httpResult, bool, error) {
	client := c.httpClient()
	ctx, cancel := clientDeadline(ctx, client)
	defer cancel()
	return c.sendTraced(ctx, roundTrip(client), method, url, auth, body)
}

// sendTraced is send, plus whether the request left this machine.
func (c *Context) sendTraced(ctx context.Context, do doFunc, method, url string, auth bearer, body []byte) (*httpResult, bool, error) {
	var sent atomic.Bool
	ctx = httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{WroteHeaders: func() { sent.Store(true) }})
	res, err := c.send(ctx, do, method, url, auth, body)
	return res, sent.Load(), err
}

// fetch is `curl -fsSL`: any status >= 400 is a failure (curl exit 22),
// returned as an *apiError.
func (c *Context) fetch(ctx context.Context, method, url string, auth bearer, body []byte) ([]byte, error) {
	res, err := c.request(ctx, method, url, auth, body)
	if err != nil {
		return nil, err
	}
	if res.Status >= 400 {
		return nil, newAPIError(res)
	}
	return res.Body, nil
}

// fetchStatus is `curl -sSL -w $'\n%{http_code}'`.
func (c *Context) fetchStatus(ctx context.Context, method, url string, auth bearer, body []byte) (*httpResult, error) {
	return c.request(ctx, method, url, auth, body)
}

// apiError is a refused call (status >= 400). It keeps what the answer
// says about the refusal: the status, the problem code and the message of
// the body, and the Retry-After header. The text stays "http status <n>":
// the code, the message and the wait come from the server, and only the
// callers that check them print them.
type apiError struct {
	Status int
	// Code is `.data.code // .code` of the body (the problem shape of the
	// api), or "" when the value does not look like a code (problemCodeRe).
	Code string
	// Message is `.data.message // .message` of the body when it is a
	// string, on one line, scrubbed and clipped for the terminal
	// (problemMessage), or "".
	Message string
	// RetryAfter is the Retry-After header; HasRetryAfter tells whether the
	// answer carried one in the delta-seconds form (see retryAfter).
	RetryAfter    time.Duration
	HasRetryAfter bool
}

func (e *apiError) Error() string { return "http status " + strconv.Itoa(e.Status) }

// problemCodeRe is the shape of an api problem code (REGISTRATION_UNAVAILABLE,
// RATE_LIMITED). The code comes from the server and goes to the terminal, so
// any other value (an escape sequence, a long text, a line break) is
// dropped. The bash twin is KUBEHZ_PROBLEM_CODE_RE (kubehz::problem_code).
var problemCodeRe = regexp.MustCompile(`^[A-Z][A-Z0-9_]{0,63}$`)

// lineBreaksAsSpaces changes each carriage return and line feed to a space.
var lineBreaksAsSpaces = strings.NewReplacer("\r", " ", "\n", " ")

// problemMessage is `.data.message // .message` of a body when it is a
// string, else "". Each carriage return and line feed becomes a space, then
// scrub and clip run: the message prints on one line, so a server message
// cannot print a line of its own. The bash twin is kubehz::problem_message.
func problemMessage(body []byte) string {
	return problemLine(body, "message")
}

// problemHelp is `.data.help // .help` of a body, read as problemMessage
// reads the message: a string only, on one line, scrubbed and clipped. The
// bash twin is kubehz::problem_help.
func problemHelp(body []byte) string {
	return problemLine(body, "help")
}

// problemLine is `.data.<key> // .<key>` of a body when it is a string,
// else "", with the steps of problemMessage. The bash twin is
// kubehz::_problem_line.
func problemLine(body []byte, key string) string {
	v, ok := parseJSON(body)
	if !ok {
		return ""
	}
	s, _ := jalt("", jget(v, "data", key), jget(v, key)).(string)
	return clip(scrub(lineBreaksAsSpaces.Replace(s)))
}

func newAPIError(res *httpResult) *apiError {
	e := &apiError{Status: res.Status}
	if code := apiCode(res.Body); problemCodeRe.MatchString(code) {
		e.Code = code
	}
	e.Message = problemMessage(res.Body)
	e.RetryAfter, e.HasRetryAfter = retryAfter(res.Header)
	return e
}

// retryAfter reads a Retry-After header in the delta-seconds form ("30"),
// the form the kubehz api sends. ok is false for no header and for any
// other form, an HTTP-date included: the bash twin reads the same form
// only, and lo then does not wait. More than retryAfterMaxDigits digits
// read as retryAfterClamp seconds, so a huge value cannot overflow. The
// caller caps the wait.
func retryAfter(h http.Header) (d time.Duration, ok bool) {
	v := strings.TrimSpace(h.Get("Retry-After"))
	if v == "" || strings.Trim(v, "0123456789") != "" {
		return 0, false
	}
	if len(v) > retryAfterMaxDigits {
		v = retryAfterClamp
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return 0, false
	}
	return time.Duration(n) * time.Second, true
}

// The register retry bound (#312). A register call that gets 503 or 429
// with Retry-After tries again: at most registerTries calls in total, and
// one wait is at most registerMaxWait, so a call waits at most two minutes.
//
// The bound holds for each call, not for the whole registration. If the
// last answer of a mode is a refusal that lo does not try again (for
// example a 502 after two 503s), lo falls back to the next mode, and that
// mode can wait again. So
// the worst case is three modes with two waits each: six minutes of
// waiting, plus up to the 2-minute response-header timeout of httpClient
// for each of the nine requests (bash curl has no timeout). A shared budget
// would need state across the bash subshells of the frozen tree for a case
// where the platform changes its answer in the middle of a call.
//
// The bash twin (kubehz::register_post) holds the same values;
// TestRegisterRetryBoundMatchesBash pins them.
const (
	registerTries   = 3
	registerMaxWait = 60 * time.Second

	// retryAfterMaxDigits and retryAfterClamp: the overflow guard of
	// retryAfter.
	retryAfterMaxDigits = 6
	retryAfterClamp     = "999999"
)

// registerUnavailableError is a register call that still got 503 or 429 with
// Retry-After on its last try. The caller stops the registration there: it
// does not fall back to the next flow, and it names the recovery command.
type registerUnavailableError struct {
	Status int
	Code   string
	Tries  int
}

func (e *registerUnavailableError) Error() string {
	return "kubehz: the platform did not register the cluster: http status " + strconv.Itoa(e.Status) + optSuffix(" ", e.Code)
}

// registerRefusedError is a register call that got a refusal (status >= 400)
// that lo does not try again. The fall back warnings name its status and
// code; a transport failure, or a refusal from the Hetzner Cloud api, is not
// one, the same as in the bash twin.
type registerRefusedError struct{ *apiError }

func (e *registerRefusedError) Unwrap() error { return e.apiError }

// refusedSuffix is " (HTTP <status>[ <code>])" for a registerRefusedError,
// else "": the part of a fall back warning that names the refusal.
func refusedSuffix(err error) string {
	var r *registerRefusedError
	if !errors.As(err, &r) {
		return ""
	}
	return " (HTTP " + strconv.Itoa(r.Status) + optSuffix(" ", r.Code) + ")"
}

// unavailable reports a refusal the server asks to try again later: 503
// or 429 with a Retry-After header. A 503 without the header (a proxy in
// front of the api, for example) gives no time to wait, so it is not
// tried again and keeps the old failure path.
func (e *apiError) unavailable() bool {
	return (e.Status == http.StatusServiceUnavailable || e.Status == http.StatusTooManyRequests) && e.HasRetryAfter
}

// errRegisterRedirect is a register call that got a redirect: lo follows
// none, and redirectRefused printed why. The registration stops
// (registerStop): each next flow posts to the same address. The bash
// twin: rc 3 of kubehz::register_post.
var errRegisterRedirect = errors.New("kubehz: the register call got a redirect")

// registerPost is POST <apiURL>/api/clusters/register with the bound above.
// It follows no redirect (requestNoRedirect): a 3xx is refused, and the
// error is errRegisterRedirect. A wait goes through the Sleep seam, so a
// cancelled context (Ctrl-C) ends it at once and the context error comes
// back. After the last try the error is *registerUnavailableError. A
// transport failure comes back as requestNoRedirect returns it.
func (c *Context) registerPost(ctx context.Context, apiURL string, auth bearer, body []byte) ([]byte, error) {
	for try := 1; ; try++ {
		res, err := c.requestNoRedirect(ctx, "POST", apiURL+"/api/clusters/register", auth, body)
		if err != nil {
			return nil, err
		}
		if res.Status/100 == 3 {
			c.redirectRefused("POST", "/api/clusters/register", res)
			return nil, errRegisterRedirect
		}
		if res.Status < 400 {
			return res.Body, nil
		}
		ae := newAPIError(res)
		if !ae.unavailable() {
			return nil, &registerRefusedError{ae}
		}
		if try >= registerTries {
			return nil, &registerUnavailableError{Status: ae.Status, Code: ae.Code, Tries: try}
		}
		wait := min(ae.RetryAfter, registerMaxWait)
		c.warnf("kubehz: the platform answered HTTP %d%s. Try %d of %d in %ds.",
			ae.Status, optSuffix(" ", ae.Code), try+1, registerTries, int(wait/time.Second))
		if err := c.sleep(ctx, wait); err != nil {
			return nil, err
		}
	}
}

func is2xx(status int) bool { return status >= 200 && status < 300 }
