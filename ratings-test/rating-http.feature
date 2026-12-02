@parallel=false
Feature: HTTP Connection Handling

  Scenario: server advertises that it closes each connection
    * url 'http://ratings:8456'
    * path 'ratings'
    * method get
    * status 200
    * match karate.response.header('Connection') == 'close'

  Scenario: testing availability probe does not load or mutate ratings
    * url 'http://ratings:8456'
    * path 'ratings'
    * method head
    * status 204

  Scenario: query and form values retain CGI percent-decoding behavior
    * url 'http://ratings:8456'
    * path 'ratings', 'cgi-encoding'
    * header Content-Type = 'application/x-www-form-urlencoded'
    * request 'rating=5&userId=%252f'
    * method put
    * status 200
    * path 'ratings', 'cgi-encoding'
    * header Content-Type = 'application/x-www-form-urlencoded'
    * request 'rating=1&userId=%2F'
    * method put
    * status 200
    * url 'http://ratings:8456/ratings/cgi-encoding?userId=%2f'
    * method get
    * status 200
    * match response.rating == 5
    * url 'http://ratings:8456/ratings/cgi-encoding?userId=%2F'
    * method get
    * status 200
    * match response.rating == 1

  Scenario: testing reset clears all ratings and can be repeated
    * url 'http://ratings:8456'
    * path 'ratings'
    * method delete
    * status 204
    * path 'ratings', 'issue-81-reset'
    * header Content-Type = 'application/x-www-form-urlencoded'
    * request 'rating=5&userId=issue-81-test'
    * method put
    * status 200
    * path 'ratings'
    * method get
    * match response == '#[1]'
    * path 'ratings/'
    * method delete
    * status 204
    * path 'ratings'
    * method get
    * match response == []
    * path 'ratings'
    * method delete
    * status 204
