package addons

// alloy_events_redact_test.go: the gate for the replace stages of the
// alloy-events addon. An Event message can hold a value, not only a name:
// the kubelet puts the output of a failed probe into the message, and the
// message of a container that does not start can quote its command line.
// The replace stages of loki.process "events" change such text into a
// fixed mark before the line goes to Loki.
//
// The test reads the stages from values.yaml (no second copy of an
// expression) and runs them in their order as stage.replace of Alloy does:
// the expression is a Go regexp, and the text of each capture group of
// each match becomes the replace text. A case is a line in the logfmt form
// of loki.source.kubernetes_events: the message is quoted, and a quote, a
// backslash, a tab or a newline in it is escaped. After a key word, a stage
// cuts the rest of the message: want shows where the cut starts.

import (
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/testutil"
)

// alloyReplaceStage is one stage.replace of the Alloy config.
type alloyReplaceStage struct {
	expr *regexp.Regexp
	repl string
}

var (
	// stageExpression reads an expression that is a raw string (backticks).
	stageExpression = regexp.MustCompile("expression\\s*=\\s*`([^`]*)`")
	stageReplace    = regexp.MustCompile(`replace\s*=\s*"([^"]*)"`)
)

// alloyReplaceStages returns the stage.replace blocks of the Alloy block
// that starts with head, in their order.
func alloyReplaceStages(t *testing.T, text, head string) []alloyReplaceStage {
	t.Helper()
	block := alloyBlock(text, head)
	if block == "" {
		t.Fatalf("the Alloy config has no block %q", head)
	}
	var out []alloyReplaceStage
	for _, b := range alloyBlocks(block, "stage.replace {") {
		e, r := stageExpression.FindStringSubmatch(b.text), stageReplace.FindStringSubmatch(b.text)
		if e == nil || r == nil {
			t.Fatalf("a stage.replace with no raw-string expression or no replace:\n%s", b.text)
		}
		re, err := regexp.Compile(e[1])
		if err != nil {
			t.Fatalf("the expression %q does not compile: %v", e[1], err)
		}
		out = append(out, alloyReplaceStage{expr: re, repl: r[1]})
	}
	return out
}

// apply runs the stage on line as stage.replace of Alloy does
// (loki/process/stages/replace.go): from left to right, the text of each
// capture group of each match becomes repl. A group that is not in the
// match, or that starts in text already replaced, stays.
func (s alloyReplaceStage) apply(line string) string {
	return s.applyBut(line, 0)
}

// applyBut runs the stage as apply does, but the text of the capture group
// skip (1 for the first group; 0: none) stays: a mutant of the stage.
func (s alloyReplaceStage) applyBut(line string, skip int) string {
	var b strings.Builder
	prev := 0
	for _, m := range s.expr.FindAllStringSubmatchIndex(line, -1) {
		for i := 2; i+1 < len(m); i += 2 {
			if m[i] < 0 || m[i] < prev || i/2 == skip {
				continue
			}
			b.WriteString(line[prev:m[i]])
			b.WriteString(s.repl)
			prev = m[i+1]
		}
	}
	b.WriteString(line[prev:])
	return b.String()
}

// redactEventLine runs each stage but the one at skip (-1: none) on line.
func redactEventLine(stages []alloyReplaceStage, skip int, line string) string {
	for i, s := range stages {
		if i != skip {
			line = s.apply(line)
		}
	}
	return line
}

// eventLogLine is a line of loki.source.kubernetes_events (log_format
// logfmt) for a Warning Event of a Pod. The stages read the text only, so
// the fields before msg are an example. strconv.Quote escapes the message
// as logfmt does (a quote, a backslash, a newline).
func eventLogLine(reason, msg string) string {
	return "name=web-0 kind=Pod objectAPIversion=v1 objectRV=100 eventRV=200 reportingcontroller=kubelet " +
		"sourcecomponent=kubelet sourcehost=node-1 reason=" + reason + " type=Warning count=1 msg=" + strconv.Quote(msg)
}

// The cases build the lines of a PEM block and the parts of a token from
// pieces, so that a secret scanner does not read their fake values as real
// ones.
var (
	fakePEMBeginRSA = "-----BEGIN RSA " + "PRIVATE KEY-----"
	fakePEMEndRSA   = "-----END RSA " + "PRIVATE KEY-----"
	fakePEMBegin    = "-----BEGIN " + "PRIVATE KEY-----"
	fakeJWT         = "eyJhbGciOiJSUzI1NiJ9" + "." + "eyJzdWIiOiJzeXN0ZW06c2EifQ" + "." + "SigJwt7xyz"
)

// alloyRedactCases are Event messages. want is the message that Loki gets
// ("": the message passes unchanged). leak is a value that must not reach
// Loki. Each stage must be the only stage that removes the leak of at
// least one case.
var alloyRedactCases = []struct {
	name, reason, msg, want, leak string
}{
	// The three forms of a probe Event (pkg/kubelet/prober/prober.go of
	// Kubernetes 1.36): "%s probe failed: %s" (line 123), "%s probe
	// errored and resulted in %s state: %s" (line 107), both Unhealthy, and
	// "%s probe warning: %s" (line 117, ProbeWarning).
	{"a failed exec probe that prints a password", "Unhealthy",
		"Liveness probe failed: psql: error: connection to server at \"db\" (10.0.0.5), port 5432 failed: FATAL:  password authentication failed for user \"app\"\n(pw ProbePass1)\nretry",
		"Liveness probe <message dropped>", "ProbePass1"},
	{"a failed HTTP probe", "Unhealthy",
		`Readiness probe failed: Get "http://10.244.1.7:8080/ready?session=ProbeUrl2": dial tcp 10.244.1.7:8080: connect: connection refused`,
		"Readiness probe <message dropped>", "ProbeUrl2"},
	{"a probe warning", "ProbeWarning",
		`Startup probe warning: Probe terminated redirects, Response body: {"session":"ProbeWarn3"}`,
		"Startup probe <message dropped>", "ProbeWarn3"},
	{"a probe that errored, with a password argument", "Unhealthy",
		`Liveness probe errored and resulted in unknown state: rpc error: code = Unknown desc = failed to exec in container: command ["check","--password","ProbeErr4"] failed`,
		"Liveness probe <message dropped>", "ProbeErr4"},
	{"a probe that errored, with a value and no key", "Unhealthy",
		`Startup probe errored and resulted in failure state: command "check --user admin ProbeArg5" exited with 2`,
		"Startup probe <message dropped>", "ProbeArg5"},
	{"a probe Event in another form", "Unhealthy",
		"probe output: the session is ProbeForm6",
		"<message dropped>", "ProbeForm6"},
	{"a PEM private key", "Failed",
		"Error: invalid config: " + fakePEMBeginRSA + "\n\tMIIEpAIBAAKCAQEA\n\tpemBody5Secret0123456789abcdef==\n" + fakePEMEndRSA,
		"Error: invalid config: " + fakePEMBeginRSA + "<redacted>", "pemBody5Secret"},
	{"a PEM block that the message cuts", "Failed",
		"Error: bad key: " + fakePEMBegin + "\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCPemCut6",
		"Error: bad key: " + fakePEMBegin + "<redacted>", "PemCut6"},
	{"a JSON Web Token", "FailedCreate",
		"Error creating: Unauthorized: " + fakeJWT,
		"Error creating: Unauthorized: <redacted>", "SigJwt7"},
	{"a bearer token in an Authorization header", "Failed",
		`Error: probe script: wget --header="Authorization: Bearer AuthTok8value" https://api.example`,
		`Error: probe script: wget --header="Authorization: <redacted>`, "AuthTok8"},
	{"basic credentials in an Authorization header", "Failed",
		"Error: proxy: Authorization: Basic dXNlcjpCYXNpYzk=",
		"Error: proxy: Authorization: <redacted>", "dXNlcjpCYXNpYzk"},
	{"an Authorization header in JSON", "Failed",
		`Error: webhook call failed: headers {"Authorization":"Bearer AuthJson33"}`,
		`Error: webhook call failed: headers {"Authorization":<redacted>`, "AuthJson33"},
	{"the user info of a URL", "Failed",
		"Error: failed to start: dial postgres://app:UriPass10@db.example:5432/app",
		"Error: failed to start: dial postgres://<redacted>@db.example:5432/app", "UriPass10"},
	{"a token as the user of a URL", "Failed",
		"Error: clone https://UserTok26@git.example/app.git: authentication required",
		"Error: clone https://<redacted>@git.example/app.git: authentication required", "UserTok26"},
	{"an @ in the password of a URL", "Failed",
		"Error: dial postgres://app:AtPass@Tail31@db.example/app",
		"Error: dial postgres://<redacted>@db.example/app", "Tail31"},
	{"a password flag with =", "Failed",
		`Error: exec: "/app --db-password=FlagPass11 --mode=prod": permission denied`,
		`Error: exec: "/app --db-password=<redacted>`, "FlagPass11"},
	{"an environment variable", "Failed",
		"Error: exec: sh -c PGPASSWORD=EnvPass12 psql -h db",
		"Error: exec: sh -c PGPASSWORD=<redacted>", "EnvPass12"},
	{"a key in JSON", "FailedCreate",
		`admission webhook denied the request: {"api_key":"JsonKey13","user":"app"}`,
		`admission webhook denied the request: {"api_key":<redacted>`, "JsonKey13"},
	{"a token in a query", "Failed",
		`Get "https://hook.example/x?access_token=QueryTok14&v=1": EOF`,
		`Get "https://hook.example/x?access_token=<redacted>`, "QueryTok14"},
	{"a password after a colon and a space", "Failed",
		"Error: init: password: ColonPass15\nretry in 5s",
		"Error: init: password: <redacted>", "ColonPass15"},
	{"a long key after a key word", "Failed",
		"Error: signing key AbCdEfGhIjKlMnOpQrStUvWxYz0123456789RunKey16 was rejected",
		"Error: signing key <redacted> was rejected", "RunKey16"},
	{"a password flag and its next argument", "Failed",
		"Error: exec: /app --api-token FlagTok17 --mode=prod: permission denied",
		"Error: exec: /app --api-token <redacted>", "FlagTok17"},
	{"a password flag in a list of arguments", "Failed",
		`Error: failed to start container "app": exec: ["/bin/check","--password","ListPass18"]: permission denied`,
		`Error: failed to start container "app": exec: ["/bin/check","--password",<redacted>`, "ListPass18"},
	{"a password flag in a Go list", "Failed",
		"Error: exec: [/bin/check --db-password GoList19]: permission denied",
		"Error: exec: [/bin/check --db-password <redacted>", "GoList19"},
	{"a password flag with a value in single quotes", "Failed",
		`Error: exec: sh -c "check --password 'SqFlag24 x'": permission denied`,
		`Error: exec: sh -c "check --password <redacted>`, "SqFlag24"},
	{"a flag with one dash", "Failed",
		"Error: exec: /app -password OneDash30 -mode prod",
		"Error: exec: /app -password <redacted>", "OneDash30"},
	{"a password flag, a tab and a newline", "Failed",
		"Error: exec: /app --password\tTabPass29\n--mode=prod",
		"Error: exec: /app --password\t<redacted>", "TabPass29"},
	{"a quoted value with a space", "Failed",
		`Error: config: password="alpha QuoteBeta20" user=app`,
		`Error: config: password=<redacted>`, "QuoteBeta20"},
	{"a quoted value with an escaped quote", "Failed",
		`Error: config: password="al\"pha EscBeta21" user=app`,
		`Error: config: password=<redacted>`, "EscBeta21"},
	// The line holds the backslash doubled (al\\'pha): a cut that ends at
	// a quote takes the escaped quote as the end.
	{"a value in single quotes with an escaped quote", "Failed",
		`Error: config: password='al\'pha EscSq25 tail' user=app`,
		`Error: config: password=<redacted>`, "EscSq25"},
	{"a quoted value with no closing quote", "Failed",
		`Error: config: password="alpha NoClose28`,
		`Error: config: password=<redacted>`, "NoClose28"},
	{"a value in single quotes", "Failed",
		"Error: init: secret='sq SqPass22' mode=prod",
		"Error: init: secret=<redacted>", "SqPass22"},
	{"a key in JSON, a space and a quoted value", "FailedCreate",
		`admission webhook denied the request: {"token": "two JsonTok23", "user": "app"}`,
		`admission webhook denied the request: {"token": <redacted>`, "JsonTok23"},
	{"a key in JSON and its value on the next line", "FailedCreate",
		"admission webhook denied the request: {\"token\":\n  \"NlTok27\",\n  \"user\": \"app\"}",
		`admission webhook denied the request: {"token":<redacted>`, "NlTok27"},
	{"a key in a Python dict", "Failed",
		`Error: bad config {'secret': 'Py Dict31', 'user': 'app'}`,
		`Error: bad config {'secret': <redacted>`, "Dict31"},
	// These pass unchanged: names stay, and so does ordinary text after a
	// key word.
	{"a pod that was scheduled", "Scheduled", "Successfully assigned default/web-0 to node-1", "", ""},
	{"a Secret that is not there", "FailedMount",
		`MountVolume.SetUp failed for volume "db-secret" : secret "db-secret" not found`, "", ""},
	{"a Secret volume with password in its name", "FailedMount",
		`MountVolume.SetUp failed for volume "db-password" : secret "db-password" not found`, "", ""},
	{"an image by digest", "Pulled",
		`Container image "registry.example/app@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" already present on machine`, "", ""},
	{"the token of a service account", "FailedMount",
		`MountVolume.SetUp failed for volume "kube-api-access-x7k2p" : failed to fetch token: serviceaccounts "default" not found`, "", ""},
	{"an image pull", "Pulled",
		`Successfully pulled image "registry.example/app:v1.2.3" in 1.2s (1.2s including waiting). Image size: 12345 bytes.`, "", ""},
	{"a container killed after its probe", "Killing", "Container app failed liveness probe, will be restarted", "", ""},
	{"a key that a Secret does not have", "Failed", "Error: couldn't find key password in Secret default/db-creds", "", ""},
	{"a URL with a port", "Failed",
		`Get "https://api.example:6443/healthz": dial tcp: lookup api.example: no such host`, "", ""},
}

func TestAlloyEventsRedact(t *testing.T) {
	t.Parallel()
	values := readYAMLMap(t, filepath.Join(testutil.RepoRoot(t), alloyEventsAddon, "values.yaml"))
	content, _ := valueAt(values, "alloy", "configMap", "content")
	text, _ := content.(string)
	stages := alloyReplaceStages(t, text, `loki.process "events" {`)
	if len(stages) == 0 {
		t.Fatal(`loki.process "events" has no stage.replace: the Event messages go to Loki unchanged`)
	}

	t.Run("the replace text is a fixed mark", func(t *testing.T) {
		for _, s := range stages {
			if s.repl == "" || strings.Contains(s.repl, "{{") {
				t.Errorf("stage.replace %s: the replace text %q must be a fixed mark that is not empty", s.expr, s.repl)
			}
		}
	})

	t.Run("each case gets its message", func(t *testing.T) {
		for _, c := range alloyRedactCases {
			want := c.want
			if want == "" {
				want = c.msg
			}
			got := redactEventLine(stages, -1, eventLogLine(c.reason, c.msg))
			if w := eventLogLine(c.reason, want); got != w {
				t.Errorf("%s:\n got: %s\nwant: %s", c.name, got, w)
			}
			if c.leak != "" && strings.Contains(got, c.leak) {
				t.Errorf("%s: %q reaches Loki: %s", c.name, c.leak, got)
			}
			if strings.Contains(c.msg, `\`) && !strings.Contains(eventLogLine(c.reason, c.msg), `\\`) {
				t.Errorf("%s: the line must hold each backslash of the message doubled, as logfmt writes it", c.name)
			}
		}
	})

	// A cut must not need the closing quote at the very end of the line. A
	// line that ends with a space or a newline gets the same cut, and its
	// closing quote stays (the logfmt stage after the cut reads the type
	// from the line). A message whose newlines have no escape gives away no
	// value either.
	t.Run("the cut holds at another end of the line", func(t *testing.T) {
		for _, c := range alloyRedactCases {
			want := c.want
			if want == "" {
				want = c.msg
			}
			line, w := eventLogLine(c.reason, c.msg), eventLogLine(c.reason, want)
			for _, end := range []string{" ", "\n"} {
				if got := redactEventLine(stages, -1, line+end); got != w+end {
					t.Errorf("%s, the line ends with %q:\n got: %q\nwant: %q", c.name, end, got, w+end)
				}
			}
			if c.leak == "" {
				continue
			}
			v := strings.ReplaceAll(line, `\n`, "\n")
			if got := redactEventLine(stages, -1, v); strings.Contains(got, c.leak) {
				t.Errorf("%s: %q reaches Loki when the newlines have no escape: %q", c.name, c.leak, got)
			}
		}
	})

	t.Run("each stage is needed: without it, a case leaks", func(t *testing.T) {
		for i, s := range stages {
			leaks := 0
			for _, c := range alloyRedactCases {
				if c.leak != "" && strings.Contains(redactEventLine(stages, i, eventLogLine(c.reason, c.msg)), c.leak) {
					leaks++
				}
			}
			if leaks == 0 {
				t.Errorf("stage.replace %d (%s): no case leaks without it, so no case tests it", i+1, s.expr)
			}
		}
	})

	// A stage with more than one capture group has one group for each form
	// of a separator after a key ("=", ":" and a quote, ":" and the value).
	// A mutant keeps the text of one group of one stage.
	t.Run("each capture group is needed: when it stays, a case leaks", func(t *testing.T) {
		for i, s := range stages {
			for g := 1; g <= s.expr.NumSubexp(); g++ {
				leaks := 0
				for _, c := range alloyRedactCases {
					line := eventLogLine(c.reason, c.msg)
					for j, o := range stages {
						if j == i {
							line = o.applyBut(line, g)
						} else {
							line = o.apply(line)
						}
					}
					if c.leak != "" && strings.Contains(line, c.leak) {
						leaks++
					}
				}
				if leaks == 0 {
					t.Errorf("stage.replace %d (%s), capture group %d: no case leaks when its text stays, so no case tests it", i+1, s.expr, g)
				}
			}
		}
	})
}
