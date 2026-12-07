@parallel=false
Feature: Basic test for setting errornous ratings

  Background:
    * def backend = java.lang.System.getenv('REST_API')
    * print 'using backend: ', backend
    * def ratingsResetUrl = java.lang.System.getenv('RATINGS_RESET_URL')
    * if (ratingsResetUrl == null) ratingsResetUrl = 'http://ratings:8456/ratings'
    * assert ratingsResetUrl != ''
    * url ratingsResetUrl
    * method delete
    * status 204

  Scenario: adding rating without rating should fail
    * url backend
    * path 'ratings/1'
    * method put
    * status 400
    * match header Content-Type == 'application/problem+json'
    * match response.type == "about:blank"
    * match response.title == "Bad Request"
    * match response.status == 400
    * match response.detail == "Missing rating"
    * match response.code == "missing-field"
    * match response.errors == [{ detail: '#string', formParameter: 'rating' }]
    * match response.field == '#notpresent'

  Scenario: adding rating without user ID should fail
    * url backend
    * path 'ratings/1'
    * form field rating = 5
    * method put
    * status 400
    * match response.detail == "Missing userId"
    * match response.code == "missing-field"
    * match response.errors == [{ detail: '#string', formParameter: 'userId' }]
    * match response.field == '#notpresent'

  Scenario Outline: adding "<rating>" as rating should fail
    * url backend
    * path 'ratings/1'
    * form field rating = <rating>
    * form field userId = 'token:v1:test'
    * method put
    * status 400
    * match response.detail == "Rating must be one of 1, 2, 3, 4, or 5"
    * match response.code == "invalid-field"
    * match response.errors == [{ detail: '#string', formParameter: 'rating' }]
    * match response.field == '#notpresent'

    Examples:
      | rating |
      | 0      |
      | -1     |
      | 6      |
      | 1.5    |
      | 'A'    |
      | ' '    |
