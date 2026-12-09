package main

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Khan/genqlient/graphql"
)

func TestSameOriginRequestRequiresExactBrowserOrigin(t *testing.T) {
	for _, testCase := range []struct {
		name    string
		origin  string
		host    string
		proto   string
		headers []string
		want    bool
	}{
		{name: "same origin", origin: "https://recipes.example", host: "recipes.example", proto: "https", want: true},
		{name: "default port", origin: "https://recipes.example", host: "recipes.example:443", proto: "https", want: true},
		{name: "wrong host", origin: "https://attacker.example", host: "recipes.example", proto: "https"},
		{name: "wrong scheme", origin: "http://recipes.example", host: "recipes.example", proto: "https"},
		{name: "missing origin", host: "recipes.example", proto: "https"},
		{name: "duplicate origin", origin: "https://recipes.example", host: "recipes.example", proto: "https", headers: []string{"https://attacker.example"}},
		{name: "spoofed proxy scheme", origin: "https://recipes.example", host: "recipes.example", proto: "https,http"},
	} {
		t.Run(testCase.name, func(t *testing.T) {
			request := httptest.NewRequest(http.MethodPost, "http://"+testCase.host+"/recipe/42/rate", nil)
			request.Host = testCase.host
			if testCase.origin != "" {
				request.Header.Add("Origin", testCase.origin)
			}
			for _, value := range testCase.headers {
				request.Header.Add("Origin", value)
			}
			if testCase.proto != "" {
				request.Header.Set("X-Forwarded-Proto", testCase.proto)
			}
			if got := sameOriginRequest(request); got != testCase.want {
				t.Fatalf("sameOriginRequest() = %v, want %v", got, testCase.want)
			}
		})
	}
}

func TestRequestTransportForwardsOnlyTrustedIdentityAndRelaysCookies(t *testing.T) {
	for _, testCase := range []struct {
		name       string
		headers    http.Header
		wantAuth   string
		wantCookie string
	}{
		{
			name: "session cookie allowlist",
			headers: http.Header{
				"Cookie": []string{"other=secret; _oauth2_proxy=session; _oauth2_proxy_0=chunk; recipe_db_test_auth=token"},
			},
			wantCookie: "_oauth2_proxy=session; _oauth2_proxy_0=chunk; recipe_db_test_auth=token",
		},
		{
			name: "testing cookie duplicates and malformed values are retained",
			headers: http.Header{
				"Cookie": []string{"recipe_db_test_auth=; recipe_db_test_auth=first", "recipe_db_test_auth; recipe_db_test_auth=second; recipe_db_test_auth_extra=ignored"},
			},
			wantCookie: "recipe_db_test_auth=; recipe_db_test_auth=first; recipe_db_test_auth; recipe_db_test_auth=second",
		},
		{
			name: "malformed testing cookie name is retained",
			headers: http.Header{
				"Cookie": []string{"recipe_db_test_auth =value; unrelated=ignored"},
			},
			wantCookie: "recipe_db_test_auth =value",
		},
		{
			name: "testing cookie value whitespace is retained",
			headers: http.Header{
				"Cookie": []string{"ignored=private; recipe_db_test_auth=token \t; unrelated=private", "recipe_db_test_auth=second "},
			},
			wantCookie: "recipe_db_test_auth=token \t; recipe_db_test_auth=second ;;",
		},
		{
			name: "malformed oauth selectors do not fall back to testing cookie",
			headers: http.Header{
				"Cookie": []string{"recipe_db_test_auth=token; _oauth2_proxy; _oauth2_proxy_bad=invalid; _oauth2_proxy_=invalid; _oauth2_proxy_broken suffix=value; _oauth2_proxyX=private; _oauth2_proxy-other=private; unrelated=private"},
			},
			wantCookie: "recipe_db_test_auth=token; _oauth2_proxy; _oauth2_proxy_bad=invalid; _oauth2_proxy_=invalid; _oauth2_proxy_broken suffix=value",
		},
		{
			name: "bearer takes precedence",
			headers: http.Header{
				"Authorization": []string{"token-id"},
				"Cookie":        []string{"_oauth2_proxy=session; recipe_db_test_auth=token"},
			},
			wantAuth: "token-id",
		},
		{
			name: "empty authorization still takes precedence",
			headers: http.Header{
				"Authorization": []string{""},
				"Cookie":        []string{"recipe_db_test_auth=token"},
			},
		},
	} {
		t.Run(testCase.name, func(t *testing.T) {
			writer := httptest.NewRecorder()
			transport := requestTransport{
				headers: testCase.headers,
				writer:  writer,
				next: roundTripFunc(func(request *http.Request) (*http.Response, error) {
					if got := request.Header.Get("Authorization"); got != testCase.wantAuth {
						t.Errorf("forwarded Authorization = %q, want %q", got, testCase.wantAuth)
					}
					gotValues, gotPresent := request.Header[http.CanonicalHeaderKey("Authorization")]
					wantValues, wantPresent := testCase.headers[http.CanonicalHeaderKey("Authorization")]
					if gotPresent != wantPresent || !reflect.DeepEqual(gotValues, wantValues) {
						t.Errorf("forwarded Authorization presence/values = %t %q, want %t %q", gotPresent, gotValues, wantPresent, wantValues)
					}
					if got := request.Header.Get("Cookie"); got != testCase.wantCookie {
						t.Errorf("forwarded Cookie = %q, want %q", got, testCase.wantCookie)
					}
					if got := request.Header.Get("Origin"); got != "http://traefik" {
						t.Errorf("forwarded Origin = %q", got)
					}
					return &http.Response{
						StatusCode: http.StatusUnauthorized,
						Header:     http.Header{"Set-Cookie": []string{"_oauth2_proxy=; Max-Age=0"}},
						Body:       io.NopCloser(strings.NewReader("denied")),
						Request:    request,
					}, nil
				}),
			}
			request := httptest.NewRequest(http.MethodPost, "http://traefik/graphql", nil)
			response, err := transport.RoundTrip(request)
			if err != nil {
				t.Fatal(err)
			}
			response.Body.Close()
			if got := writer.Header().Values("Set-Cookie"); len(got) != 1 || got[0] != "_oauth2_proxy=; Max-Age=0" {
				t.Fatalf("Set-Cookie was not relayed: %v", got)
			}
		})
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func graphqlTestServer(handler http.Handler) *httptest.Server {
	server := httptest.NewUnstartedServer(handler)
	server.Config.Protocols = new(http.Protocols)
	server.Config.Protocols.SetHTTP1(true)
	server.Config.Protocols.SetUnencryptedHTTP2(true)
	server.Start()
	return server
}

func TestGraphQLClientsUseH2CAndReuseConnections(t *testing.T) {
	for _, testCase := range []struct {
		name            string
		public, testing bool
	}{
		{name: "public", public: true},
		{name: "identity scoped"},
		{name: "mock session", public: true, testing: true},
	} {
		t.Run(testCase.name, func(t *testing.T) {
			var mu sync.Mutex
			addresses := make(map[string]bool)
			var concurrent atomic.Bool
			arrived := make(chan struct{}, 16)
			release := make(chan struct{})
			payload := strings.Repeat("complete response ", 2000)
			upstream := graphqlTestServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.ProtoMajor != 2 || r.TLS != nil || r.Close || r.Header.Get("Connection") != "" {
					t.Errorf("expected reusable h2c request, got %s TLS=%v Close=%v", r.Proto, r.TLS != nil, r.Close)
				}
				if r.Header.Get("Origin") != "http://traefik" {
					t.Error("lost trusted ingress origin")
				}
				wantAuth, wantCookie := "******", ""
				if testCase.public {
					wantAuth = ""
				}
				if testCase.testing {
					wantCookie = "recipe_db_mock_session=session"
				}
				if r.Header.Get("Authorization") != wantAuth || r.Header.Get("Cookie") != wantCookie {
					t.Errorf("unexpected credentials: Authorization=%q Cookie=%q", r.Header.Get("Authorization"), r.Header.Get("Cookie"))
				}
				mu.Lock()
				addresses[r.RemoteAddr] = true
				mu.Unlock()
				if concurrent.Load() {
					arrived <- struct{}{}
					<-release
				}
				fmt.Fprintf(w, `{"data":{"value":%q}}`, payload)
			}))
			defer upstream.Close()
			send := func() {
				request := httptest.NewRequest(http.MethodGet, "http://browse/", nil)
				request.Header.Set("Authorization", "******")
				request.Header.Set("Cookie", "_oauth2_proxy=private; recipe_db_mock_session=session")
				var client graphql.Client
				if testCase.public {
					client = graphql.NewClient(upstream.URL, &http.Client{Transport: requestTransport{public: true}})
					client = publicClient(client, upstream.URL, request, testCase.testing)
				} else {
					client, _ = requestScopedClient(upstream.URL, request, httptest.NewRecorder())
				}
				var data struct{ Value string }
				err := client.MakeRequest(context.Background(), &graphql.Request{Query: "query Test { value }"}, &graphql.Response{Data: &data})
				if err != nil || data.Value != payload {
					t.Errorf("incomplete response: bytes=%d error=%v", len(data.Value), err)
				}
			}
			send()
			send()
			concurrent.Store(true)
			var workers sync.WaitGroup
			for range 16 {
				workers.Go(send)
			}
			deadline := time.NewTimer(5 * time.Second)
			defer deadline.Stop()
		waitForStreams:
			for range 16 {
				select {
				case <-arrived:
				case <-deadline.C:
					t.Error("concurrent streams did not overlap")
					break waitForStreams
				}
			}
			close(release)
			workers.Wait()
			mu.Lock()
			defer mu.Unlock()
			if len(addresses) != 1 {
				t.Errorf("new request-scoped clients used %d connections, want one shared connection", len(addresses))
			}
		})
	}
}

func TestRequestTransportRejectsHTTP1OnlyPeer(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor == 1 && r.Method != "PRI" {
			t.Errorf("silently fell back to HTTP/1: %s %s", r.Method, r.URL)
		}
		http.Error(w, "HTTP/1 only", http.StatusHTTPVersionNotSupported)
	}))
	defer upstream.Close()
	client := &http.Client{Timeout: 2 * time.Second, Transport: requestTransport{}}
	response, err := client.Post(upstream.URL, "application/json", strings.NewReader("{}"))
	if response != nil {
		response.Body.Close()
	}
	if err == nil {
		t.Fatal("HTTP/1-only peer must fail, not return a response")
	}
}

func TestRequestTransportPreservesTrailingCookieWhitespaceOnWire(t *testing.T) {
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 1 {
			t.Errorf("mock-facing hop should remain HTTP/1, got %s", r.Proto)
		}
		if got := r.Header.Get("Cookie"); got != "recipe_db_test_auth=token ;" {
			t.Errorf("cookie on wire = %q, want trailing value whitespace preserved", got)
		}
		w.WriteHeader(http.StatusUnauthorized)
	}))
	defer backend.Close()
	target, err := url.Parse(backend.URL)
	if err != nil {
		t.Fatal(err)
	}
	upstream := graphqlTestServer(httputil.NewSingleHostReverseProxy(target))
	defer upstream.Close()
	transport := requestTransport{
		headers: http.Header{"Cookie": []string{"recipe_db_test_auth=token "}},
		writer:  httptest.NewRecorder(),
	}
	response, err := transport.RoundTrip(httptest.NewRequest(http.MethodPost, upstream.URL, nil))
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusUnauthorized {
		t.Fatalf("unexpected upstream status %d", response.StatusCode)
	}
}

func TestMalformedOAuthSelectorCannotFallBackToTestingCookie(t *testing.T) {
	for _, selector := range []string{"_oauth2_proxy", "_oauth2_proxy_bad=invalid", "_oauth2_proxy_=invalid", "_oauth2_proxy_bad trailing=value"} {
		t.Run(selector, func(t *testing.T) {
			writer := httptest.NewRecorder()
			transport := requestTransport{
				headers: http.Header{"Cookie": []string{selector + "; recipe_db_test_auth=valid"}},
				writer:  writer,
				next: roundTripFunc(func(request *http.Request) (*http.Response, error) {
					status := http.StatusOK // Simulate testing-cookie fallback if the selector was lost.
					if request.Header.Get("Cookie") == selector+"; recipe_db_test_auth=valid" {
						status = http.StatusUnauthorized
					}
					return &http.Response{StatusCode: status, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(""))}, nil
				}),
			}
			response, err := transport.RoundTrip(httptest.NewRequest(http.MethodPost, "http://traefik/graphql", nil))
			if err != nil {
				t.Fatal(err)
			}
			response.Body.Close()
			if response.StatusCode != http.StatusUnauthorized {
				t.Fatal("lost OAuth selector allowed testing-cookie fallback")
			}
		})
	}
}

func TestConcurrentRequestTransportsIsolateCookiesAndCredentials(t *testing.T) {
	var mu sync.Mutex
	addresses := make(map[string]bool)
	var concurrent atomic.Bool
	arrived := make(chan struct{}, 32)
	release := make(chan struct{})
	upstream := graphqlTestServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var index int
		if _, err := fmt.Sscanf(r.URL.Path, "/%d", &index); err != nil {
			t.Error(err)
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		value := fmt.Sprintf("fixture-%d", index)
		wantAuth, wantCookie := "", "_oauth2_proxy="+value+"; recipe_db_test_auth="+value
		if index%3 == 0 {
			wantAuth, wantCookie = "Bearer "+value, ""
		} else if index%3 == 2 {
			wantCookie = ""
		}
		if wantCookie != "" {
			wantCookie += "; "
		}
		wantCookie += "recipe_db_mock_session=" + value
		if r.Header.Get("Authorization") != wantAuth || r.Header.Get("Cookie") != wantCookie {
			t.Errorf("request %d received another identity's credentials", index)
		}
		for _, header := range []string{"X-Auth-Request-Email", "X-Internal-Ingress-Token"} {
			if r.Header.Get(header) != "" {
				t.Errorf("request forwarded untrusted %s", header)
			}
		}
		mu.Lock()
		addresses[r.RemoteAddr] = true
		mu.Unlock()
		if concurrent.Load() {
			arrived <- struct{}{}
			<-release
		}
		w.Header().Add("Set-Cookie", "_oauth2_proxy="+value+"-renewed; Path=/; HttpOnly")
		w.Header().Add("Set-Cookie", "_oauth2_proxy_0=; Max-Age=0; Path=/")
		w.WriteHeader(http.StatusUnauthorized + index%2)
		io.WriteString(w, `{"data":null}`)
	}))
	defer upstream.Close()
	send := func(index int) {
		value := fmt.Sprintf("fixture-%d", index)
		headers := http.Header{
			"Cookie":                   []string{"unrelated=private; _oauth2_proxy=" + value},
			"X-Auth-Request-Email":     []string{"spoof@example.test"},
			"X-Internal-Ingress-Token": []string{"spoof"},
		}
		headers.Add("Cookie", "recipe_db_test_auth="+value)
		if index%3 == 0 {
			headers.Set("Authorization", "Bearer "+value)
		} else if index%3 == 2 {
			headers.Del("Cookie")
		}
		headers.Add("Cookie", "recipe_db_mock_session="+value)
		writer := httptest.NewRecorder()
		renewal := "_oauth2_proxy=" + value + "-renewed; Path=/; HttpOnly"
		clearing := "_oauth2_proxy_0=; Max-Age=0; Path=/"
		request := httptest.NewRequest(http.MethodGet, "http://browse/", nil)
		request = request.WithContext(context.WithValue(request.Context(), testingModeKey{}, true))
		request.Header = headers
		client, status := requestScopedClient(fmt.Sprintf("%s/%d", upstream.URL, index), request, writer)
		err := client.MakeRequest(context.Background(), &graphql.Request{Query: "query Test { value }"}, &graphql.Response{})
		if err == nil || *status != http.StatusUnauthorized+index%2 {
			t.Errorf("request %d lost upstream failure: status=%d error=%v", index, *status, err)
		}
		cookies := writer.Header().Values("Set-Cookie")
		if len(cookies) != 2 || cookies[0] != renewal || cookies[1] != clearing {
			t.Errorf("request %d did not relay its own renewal and clearing cookies", index)
		}
	}
	send(0)
	concurrent.Store(true)
	var workers sync.WaitGroup
	for index := range 32 {
		workers.Go(func() { send(index) })
	}
	deadline := time.NewTimer(5 * time.Second)
	defer deadline.Stop()
waitForIdentities:
	for range 32 {
		select {
		case <-arrived:
		case <-deadline.C:
			t.Error("distinct-identity streams did not overlap")
			break waitForIdentities
		}
	}
	close(release)
	workers.Wait()
	mu.Lock()
	defer mu.Unlock()
	if len(addresses) != 1 {
		t.Errorf("distinct identities used %d connections, want one shared connection", len(addresses))
	}
}

func (roundTrip roundTripFunc) RoundTrip(request *http.Request) (*http.Response, error) {
	return roundTrip(request)
}
