@parallel=false
Feature: Rounding Ratings

  Background:
    * def backend = java.lang.System.getenv('REST_API')
    * print 'using backend: ', backend
    * def ratingsResetUrl = java.lang.System.getenv('RATINGS_RESET_URL')
    * if (ratingsResetUrl == null) ratingsResetUrl = 'http://ratings:8456/ratings'
    * assert ratingsResetUrl != ''
    * url ratingsResetUrl
    * method delete
    * status 204

  Scenario: adding rating should always be rounded to half stars
    * url backend

    * path 'ratings/1'
    * form field rating = 4
    * form field userId = 'token:v1:user1'
    * method put
    * status 200
    * match response.rating == 4

    * path 'ratings/1'
    * form field rating = 3
    * form field userId = 'token:v1:user2'
    * method put
    * status 200
    * match response.rating == 3.5

    * path 'ratings/1'
    * form field rating = 3
    * form field userId = 'token:v1:user3'
    * method put
    * status 200
    * match response.rating == 3.5

    * path 'ratings/1'
    * form field rating = 1
    * form field userId = 'token:v1:user4'
    * method put
    * status 200
    * match response.rating == 3

  Scenario: a non-midpoint average rounds up to the nearest half star
    * url backend
    * path 'ratings/1'
    * form field rating = 2
    * form field userId = 'token:v1:user1'
    * method put
    * status 200

    * path 'ratings/1'
    * form field rating = 3
    * form field userId = 'token:v1:user2'
    * method put
    * status 200

    * path 'ratings/1'
    * form field rating = 5
    * form field userId = 'token:v1:user3'
    * method put
    * status 200
    * match response == {id: "1", rating: 3.5, count: 3}
