package main

import (
	"context"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/Khan/genqlient/graphql"
)

func sameOriginRequest(request *http.Request) bool {
	values := request.Header.Values("Origin")
	if len(values) != 1 {
		return false
	}
	origin, err := url.Parse(values[0])
	if err != nil || origin.User != nil || origin.Path != "" || origin.RawQuery != "" ||
		origin.Fragment != "" || origin.Hostname() == "" {
		return false
	}
	proto := request.Header.Values("X-Forwarded-Proto")
	if len(proto) > 1 {
		return false
	}
	scheme := ""
	if len(proto) == 1 {
		scheme = proto[0]
	}
	if scheme == "" {
		if request.TLS != nil {
			scheme = "https"
		} else {
			scheme = "http"
		}
	}
	if !strings.EqualFold(scheme, "http") && !strings.EqualFold(scheme, "https") {
		return false
	}
	if !strings.EqualFold(origin.Scheme, scheme) {
		return false
	}
	requestOrigin, err := url.Parse("//" + request.Host)
	if err != nil || requestOrigin.User != nil || requestOrigin.Hostname() == "" ||
		!strings.EqualFold(origin.Hostname(), requestOrigin.Hostname()) {
		return false
	}
	originPort, requestPort := origin.Port(), requestOrigin.Port()
	if originPort == "" {
		originPort = defaultPort(origin.Scheme)
	}
	if requestPort == "" {
		requestPort = defaultPort(scheme)
	}
	return originPort == requestPort
}

func defaultPort(scheme string) string {
	if strings.EqualFold(scheme, "https") {
		return "443"
	}
	if strings.EqualFold(scheme, "http") {
		return "80"
	}
	return ""
}

// Match the ingress OAuth selector, including malformed cookies that must not fall back.
var oauthCookieSelector = regexp.MustCompile(`^_oauth2_proxy(_[^=;\s]*)?(=|;|\s|$)`)

type testingModeKey struct{}
type publicClientKey struct{}

func mockSessionCookies(headers http.Header) []string {
	var cookies []string
	for _, header := range headers.Values("Cookie") {
		for _, part := range strings.Split(header, ";") {
			part = strings.TrimLeft(part, " \t")
			name, _, _ := strings.Cut(part, "=")
			if strings.TrimSpace(name) == "recipe_db_mock_session" {
				cookies = append(cookies, part)
			}
		}
	}
	return cookies
}

func cookieHeader(cookies []string) string {
	value := strings.Join(cookies, "; ")
	if strings.HasSuffix(value, " ") || strings.HasSuffix(value, "\t") {
		// HTTP/2 splits Cookie fields at semicolons and drops the final delimiter.
		// Keep an empty part so a later HTTP/1 hop cannot trim value whitespace.
		value += ";;"
	}
	return value
}

func publicClient(client graphql.Client, endpoint string, request *http.Request, testing bool) graphql.Client {
	if !testing {
		return client
	}
	cookies := mockSessionCookies(request.Header)
	if len(cookies) == 0 {
		return client
	}
	return graphql.NewClient(endpoint, &http.Client{
		Timeout: 10 * time.Second,
		Transport: requestTransport{
			headers: http.Header{"Cookie": {cookieHeader(cookies)}}, testing: true, public: true,
		},
	})
}

func clientFromContext(ctx context.Context, fallback graphql.Client) graphql.Client {
	if client, ok := ctx.Value(publicClientKey{}).(graphql.Client); ok {
		return client
	}
	return fallback
}

func bypassPageCache(request *http.Request, testing bool) bool {
	if !testing {
		return false
	}
	for _, value := range request.Header.Values("Cache-Control") {
		for _, directive := range strings.Split(value, ",") {
			name, _, _ := strings.Cut(strings.TrimSpace(directive), "=")
			if strings.EqualFold(strings.TrimSpace(name), "no-cache") || strings.EqualFold(strings.TrimSpace(name), "no-store") {
				return true
			}
		}
	}
	return false
}

type requestTransport struct {
	next    http.RoundTripper
	headers http.Header
	writer  http.ResponseWriter
	status  *int
	testing bool
	public  bool
}

var graphqlTransport = func() *http.Transport {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.Protocols = new(http.Protocols)
	transport.Protocols.SetUnencryptedHTTP2(true)
	return transport
}()

func (transport requestTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	request = request.Clone(request.Context())
	request.Header = request.Header.Clone()
	values, present := transport.headers[http.CanonicalHeaderKey("Authorization")]
	if present && !transport.public {
		for _, value := range values {
			request.Header.Add("Authorization", value)
		}
	}
	cookies := make([]string, 0)
	if !present && !transport.public {
		for _, cookie := range transport.headers.Values("Cookie") {
			for _, part := range strings.Split(cookie, ";") {
				part = strings.TrimLeft(part, " \t")
				name, _, _ := strings.Cut(part, "=")
				if strings.TrimSpace(name) == "recipe_db_test_auth" || oauthCookieSelector.MatchString(part) {
					cookies = append(cookies, part)
				}
			}
		}
	}
	if transport.testing {
		cookies = append(cookies, mockSessionCookies(transport.headers)...)
	}
	if len(cookies) > 0 {
		request.Header.Set("Cookie", cookieHeader(cookies))
	}
	request.Header.Set("Origin", "http://traefik")

	next := transport.next
	if next == nil {
		next = graphqlTransport
	}
	response, err := next.RoundTrip(request)
	if response != nil {
		if transport.status != nil {
			*transport.status = response.StatusCode
		}
		if transport.writer != nil {
			for _, cookie := range response.Header.Values("Set-Cookie") {
				transport.writer.Header().Add("Set-Cookie", cookie)
			}
		}
	}
	return response, err
}

func requestScopedClient(endpoint string, request *http.Request, writer http.ResponseWriter) (graphql.Client, *int) {
	status := 0
	client := graphql.NewClient(endpoint, &http.Client{
		Timeout:   10 * time.Second,
		Transport: requestTransport{headers: request.Header.Clone(), writer: writer, status: &status, testing: request.Context().Value(testingModeKey{}) == true},
	})
	return client, &status
}
