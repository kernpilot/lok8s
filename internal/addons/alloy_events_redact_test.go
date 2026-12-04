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
// of loki.source.kubernetes_events: the message is quoted (Go's %q), and a
// quote, a backslash, a tab, a newline and a character that does not print
// are escapes in it. A message with a credential key word anywhere in it
// loses all of its text, and so does a message with a character that is
// not ASCII or with an escape other than \", \t, \n and \r.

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
// as Alloy does (it writes msg with %q): a quote, a backslash, a newline, a
// tab, a carriage return, and a character that does not print (\x7f, or
// \u with four hex digits).
func eventLogLine(reason, msg string) string {
	return "name=web-0 kind=Pod objectAPIversion=v1 objectRV=100 eventRV=200 reportingcontroller=kubelet " +
		"sourcecomponent=kubelet sourcehost=node-1 reason=" + reason + " type=Warning count=1 msg=" + strconv.Quote(msg)
}

// credentialMark is the message of an Event with a credential key word.
const credentialMark = "<redacted: credential key word>"

// escapeMark is the message of an Event with a character that is not ASCII,
// or with an escape other than \", \t, \n and \r.
const escapeMark = "<redacted: escape or non-ASCII character>"

// The cases build the lines of a PEM block and the parts of a token from
// pieces, so that a secret scanner does not read their fake values as real
// ones. bigMessage is about 9 KiB: its value is at the start, and its key
// word at the end.
var (
	fakePEMBeginRSA = "-----BEGIN RSA " + "PRIVATE KEY-----"
	fakePEMEndRSA   = "-----END RSA " + "PRIVATE KEY-----"
	fakePEMBegin    = "-----BEGIN " + "PRIVATE KEY-----"
	fakeJWT         = "eyJhbGciOiJSUzI1NiJ9" + "." + "eyJzdWIiOiJzeXN0ZW06c2EifQ" + "." + "SigJwt7xyz"
	bigMessage      = "Error: Big48 comes first, " + strings.Repeat("filler ", 1317) + "and the token comes last"
)

// alloyRedactCases are Event messages. want is the message that Loki gets
// ("": the message passes unchanged). leak is a value that must not reach
// Loki. Each stage must be the only stage that removes the leak of at
// least one case.
var alloyRedactCases = []struct {
	name, reason, msg, want, leak string
}{
	// The three forms of a probe Event (pkg/kubelet/prober/prober.go of the
	// Kubernetes v1.36.0 source): "%s probe failed: %s" (line 123), "%s probe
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
	{"a probe output of two lines with no key word", "Unhealthy",
		"Readiness probe failed: HTTP probe failed with statuscode: 503\nstate: ProbeTwo53",
		"Readiness probe <message dropped>", "ProbeTwo53"},
	// A credential key word anywhere: all of the message goes.
	{"a PEM private key", "Failed",
		"Error: invalid config: " + fakePEMBeginRSA + "\n\tMIIEpAIBAAKCAQEA\n\tpemBody5Secret0123456789abcdef==\n" + fakePEMEndRSA,
		credentialMark, "pemBody5Secret"},
	{"a PEM block that the message cuts", "Failed",
		"Error: bad key: " + fakePEMBegin + "\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCPemCut6",
		credentialMark, "PemCut6"},
	{"a bearer token in an Authorization header", "Failed",
		`Error: probe script: wget --header="Authorization: Bearer AuthTok8value" https://api.example`,
		credentialMark, "AuthTok8"},
	{"basic credentials in an Authorization header", "Failed",
		"Error: proxy: Authorization: Basic dXNlcjpCYXNpYzk=",
		credentialMark, "dXNlcjpCYXNpYzk"},
	{"an Authorization header in JSON", "Failed",
		`Error: webhook call failed: headers {"Authorization":"Bearer AuthJson33"}`,
		credentialMark, "AuthJson33"},
	{"a bearer token with no header", "Failed",
		"Error: webhook replied: Bearer BearerTok49 is not valid",
		credentialMark, "BearerTok49"},
	{"a password flag with =", "Failed",
		`Error: exec: "/app --db-password=FlagPass11 --mode=prod": permission denied`,
		credentialMark, "FlagPass11"},
	{"an environment variable", "Failed",
		"Error: exec: sh -c PGPASSWORD=EnvPass12 psql -h db",
		credentialMark, "EnvPass12"},
	{"a key in JSON", "FailedCreate",
		`admission webhook denied the request: {"api_key":"JsonKey13","user":"app"}`,
		credentialMark, "JsonKey13"},
	{"a token in a query", "Failed",
		`Get "https://hook.example/x?access_token=QueryTok14&v=1": EOF`,
		credentialMark, "QueryTok14"},
	{"a password after a colon and a space", "Failed",
		"Error: init: password: ColonPass15\nretry in 5s",
		credentialMark, "ColonPass15"},
	{"a password flag and its next argument", "Failed",
		"Error: exec: /app --api-token FlagTok17 --mode=prod: permission denied",
		credentialMark, "FlagTok17"},
	{"a password flag in a list of arguments", "Failed",
		`Error: failed to start container "app": exec: ["/bin/check","--password","ListPass18"]: permission denied`,
		credentialMark, "ListPass18"},
	{"a password flag in a Go list", "Failed",
		"Error: exec: [/bin/check --db-password GoList19]: permission denied",
		credentialMark, "GoList19"},
	{"a password flag with a value in single quotes", "Failed",
		`Error: exec: sh -c "check --password 'SqFlag24 x'": permission denied`,
		credentialMark, "SqFlag24"},
	{"a flag with one dash", "Failed",
		"Error: exec: /app -password OneDash30 -mode prod",
		credentialMark, "OneDash30"},
	{"a password flag, a tab and a newline", "Failed",
		"Error: exec: /app --password\tTabPass29\n--mode=prod",
		credentialMark, "TabPass29"},
	{"a quoted value with a space", "Failed",
		`Error: config: password="alpha QuoteBeta20" user=app`,
		credentialMark, "QuoteBeta20"},
	{"a quoted value with an escaped quote", "Failed",
		`Error: config: password="al\"pha EscBeta21" user=app`,
		credentialMark, "EscBeta21"},
	{"a value in single quotes with an escaped quote", "Failed",
		`Error: config: password='al\'pha EscSq25 tail' user=app`,
		credentialMark, "EscSq25"},
	{"a quoted value with no closing quote", "Failed",
		`Error: config: password="alpha NoClose28`,
		credentialMark, "NoClose28"},
	{"a value in single quotes", "Failed",
		"Error: init: secret='sq SqPass22' mode=prod",
		credentialMark, "SqPass22"},
	{"a key in JSON, a space and a quoted value", "FailedCreate",
		`admission webhook denied the request: {"token": "two JsonTok23", "user": "app"}`,
		credentialMark, "JsonTok23"},
	{"a key in JSON and its value on the next line", "FailedCreate",
		"admission webhook denied the request: {\"token\":\n  \"NlTok27\",\n  \"user\": \"app\"}",
		credentialMark, "NlTok27"},
	{"a key in a Python dict", "Failed",
		`Error: bad config {'secret': 'Py Dict31', 'user': 'app'}`,
		credentialMark, "Dict31"},
	// The line holds the backslashes of the message doubled: the key is
	// \\\"password\\\" there.
	{"a key in escaped quotes", "Failed",
		`Error: bad config {\"password\":\"EscKey40\"}`,
		credentialMark, "EscKey40"},
	{"a tab before the =", "Failed",
		"Error: config: password\t=TabSep41",
		credentialMark, "TabSep41"},
	{"a space before the colon", "Failed",
		"Error: config: password : SpaceColon42",
		credentialMark, "SpaceColon42"},
	{"a value before the key word", "Failed",
		"Error: ValFirst45 is the password of the admin",
		credentialMark, "ValFirst45"},
	{"a key word in upper case", "Failed",
		"Error: DB_PASSWORD=Upper46 is not valid",
		credentialMark, "Upper46"},
	{"api and key split by an escaped quote", "FailedCreate",
		`admission webhook denied the request: {"api\"_key": "Split47"}`,
		credentialMark, "Split47"},
	{"a message of about 9 KiB, the value first and the key word last", "Failed",
		bigMessage, credentialMark, "Big48"},
	{"a client secret", "Failed",
		"Error: oidc: client_secret ClientSec50 was rejected",
		credentialMark, "ClientSec50"},
	{"a short value after passphrase", "Failed",
		"Error: gpg: bad passphrase Pp60, try again",
		credentialMark, "Pp60"},
	{"a short value after credential", "Failed",
		"Error: registry credential Cred61 was rejected",
		credentialMark, "Cred61"},
	{"a short value after cookie", "Failed",
		"Error: upstream set cookie sid=Ck62 and failed",
		credentialMark, "Ck62"},
	{"a short value after session", "Failed",
		"Error: session Ss63 has expired",
		credentialMark, "Ss63"},
	{"a short value after signature", "FailedCreate",
		"admission webhook denied the request: image signature Sig64 does not verify",
		credentialMark, "Sig64"},
	// logfmt writes a tab, a newline and a carriage return as \t, \n and
	// \r: two characters, the second a letter.
	{"a tab between api and key", "Failed",
		"Error: config: api\tkey=TabKey65",
		credentialMark, "TabKey65"},
	{"a newline between access and key", "Failed",
		"Error: config: access\nkey: NlKey66",
		credentialMark, "NlKey66"},
	{"a carriage return between private and key", "Failed",
		"Error: config: private\rkey CrKey67",
		credentialMark, "CrKey67"},
	// A character that is not ASCII, or an escape other than \", \t, \n and
	// \r: all of the message goes. Such a character can hide a key word.
	// The source holds no character that is not ASCII: \x5c is a
	// backslash, and the other \x escapes are the UTF-8 bytes of a letter.
	{"a key word that holds the text of an escape", "Failed",
		"Error: config: pass\x5cu0077ord=Lit68",
		escapeMark, "Lit68"},
	{"a backslash in a key word", "Failed",
		`Error: config: pass\word=Dbl69`,
		escapeMark, "Dbl69"},
	{"a zero-width space (U+200B) in a key word", "Failed",
		"Error: config: pass\xe2\x80\x8bword=Zw70",
		escapeMark, "Zw70"},
	{"a Cyrillic a (U+0430) in a key word", "Failed",
		"Error: config: p\xd0\xb0ssword=Cyr71",
		escapeMark, "Cyr71"},
	{"a message of two lines with letters that are not ASCII (U+00FC, U+00DF)", "BackOff",
		"Back-off restarting failed container app\nlast log: Gr\xc3\xbc\xc3\x9fe Uml72",
		escapeMark, "Uml72"},
	{"a control character in a message", "Failed",
		"Error: config: user=app\x7fDel73",
		escapeMark, "Del73"},
	// An ordinary message with a key word goes too: the cost of the drop.
	{"a Secret that is not there", "FailedMount",
		`MountVolume.SetUp failed for volume "db-creds" : secret "db-creds" not found`,
		credentialMark, ""},
	{"a quoted Secret name that is not there", "FailedMount",
		`MountVolume.SetUp failed for volume "db" : secret "db" not found`,
		credentialMark, ""},
	{"the token of a service account", "FailedMount",
		`MountVolume.SetUp failed for volume "kube-api-access-x7k2p" : failed to fetch token: serviceaccounts "default" not found`,
		credentialMark, ""},
	{"a key that a Secret does not have", "Failed", "Error: couldn't find key password in Secret default/db-creds",
		credentialMark, ""},
	// The value with no key word.
	{"a JSON Web Token", "FailedCreate",
		"Error creating: Unauthorized: " + fakeJWT,
		"Error creating: Unauthorized: <redacted>", "SigJwt7"},
	{"the user info of a URL", "Failed",
		"Error: failed to start: dial postgres://app:UriPass10@db.example:5432/app",
		"Error: failed to start: dial postgres://<redacted>@db.example:5432/app", "UriPass10"},
	{"a token as the user of a URL", "Failed",
		"Error: clone https://UserTok26@git.example/app.git: authentication required",
		"Error: clone https://<redacted>@git.example/app.git: authentication required", "UserTok26"},
	{"an @ in the password of a URL", "Failed",
		"Error: dial postgres://app:AtPass@Tail31@db.example/app",
		"Error: dial postgres://<redacted>@db.example/app", "Tail31"},
	{"user and password in a URL with no scheme", "Failed",
		"Error: fetch //deploy:NoScheme43@git.example/app: denied",
		"Error: fetch //<redacted>@git.example/app: denied", "NoScheme43"},
	{"a token as the user of a URL with no scheme", "Failed",
		"Error: fetch //UserTok52@git.example/app: denied",
		"Error: fetch //<redacted>@git.example/app: denied", "UserTok52"},
	{"an encoded @ in a URL", "Failed",
		"Error: dial https://app:Pct44%40db.example/app: connection refused",
		"Error: dial https://<redacted>/app: connection refused", "Pct44"},
	{"an encoded @ in a URL with no scheme", "Failed",
		"Error: fetch //deploy:PctNs54%40git.example/app: denied",
		"Error: fetch //<redacted>/app: denied", "PctNs54"},
	{"a URL that the message cuts after the password", "Failed",
		"Error: dial https://app:CutUrl51",
		"Error: dial https://<redacted>", "CutUrl51"},
	{"a URL with no scheme that the message cuts after the password", "Failed",
		"Error: fetch //deploy:CutNs77",
		"Error: fetch //<redacted>", "CutNs77"},
	{"an encoded : and @ in a URL", "Failed",
		"Error: dial https://user%3APct74%40db.example/app: connection refused",
		"Error: dial https://<redacted>/app: connection refused", "Pct74"},
	{"an encoded : in lower case, in a URL with no scheme", "Failed",
		"Error: fetch //deploy%3aPct75/app: denied",
		"Error: fetch //<redacted>/app: denied", "Pct75"},
	{"a password that starts with a digit before an encoded @", "Failed",
		"Error: dial //user:1234Pct76%40db.example/app: denied",
		"Error: dial //<redacted>/app: denied", "Pct76"},
	{"a long key after a key word", "Failed",
		"Error: signing key AbCdEfGhIjKlMnOpQrStUvWxYz0123456789RunKey16 was rejected",
		"Error: signing key <redacted> was rejected", "RunKey16"},
	// These pass unchanged: no key word, and no value form.
	{"a pod that was scheduled", "Scheduled", "Successfully assigned default/web-0 to node-1", "", ""},
	{"an image by digest", "Pulled",
		`Container image "registry.example/app@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" already present on machine`, "", ""},
	{"an image pull", "Pulled",
		`Successfully pulled image "registry.example/app:v1.2.3" in 1.2s (1.2s including waiting). Image size: 12345 bytes.`, "", ""},
	{"a container killed after its probe", "Killing", "Container app failed liveness probe, will be restarted", "", ""},
	{"a URL with a port", "Failed",
		`Get "https://api.example:6443/healthz": dial tcp: lookup api.example: no such host`, "", ""},
	{"a URL with no scheme and a port", "Failed",
		"Error: dial //registry.example:5000/v2/: i/o timeout", "", ""},
	{"an IPv6 URL with a port", "Failed",
		`Get "https://[fd00::1]:6443/healthz": context deadline exceeded`, "", ""},
	{"a URL with a port and an encoded path", "Failed",
		`Get "https://api.example:6443/apis/a%2Fb%3Ac": EOF`, "", ""},
	{"a message of three lines with no key word", "BackOff",
		"Back-off restarting failed container app in pod web-0\nexit code 1\nlast state: Terminated", "", ""},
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
		if len(bigMessage) < 9*1024 {
			t.Errorf("bigMessage has %d bytes, want 9 KiB or more", len(bigMessage))
		}
	})

	// A drop must not need the closing quote at the very end of the line. A
	// line that ends with a space or a newline gets the same message, and
	// its closing quote stays (the logfmt stage after the replace reads the
	// type from the line). A message whose newlines have no escape gives
	// away no value either.
	t.Run("the drop holds at another end of the line", func(t *testing.T) {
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

	// A mutant keeps the text of one capture group of one stage.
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
