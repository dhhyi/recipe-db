@parallel=false
Feature: All Ratings Endpoint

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

    * path 'ratings/1'
    * form field rating = 3
    * form field userId = 'token:v1:user2'
    * method put
    * status 200

    * path 'ratings/2'
    * form field rating = 5
    * form field userId = 'token:v1:user1'
    * method put
    * status 200

    * path 'ratings/3'
    * form field rating = 3
    * form field userId = 'token:v1:user2'
    * method put
    * status 200

    * path 'ratings'
    * method get
    * status 200
    * match response contains {id: "1", rating: 3.5, count: 2}
    * match response contains {id: "2", rating: 5, count: 1}
    * match response contains {id: "3", rating: 3, count: 1}

  Scenario: userId query selects the own vote and returns null when absent
    * url backend
    * path 'ratings/1'
    * form field rating = 4
    * form field userId = 'token:v1:user1'
    * method put
    * status 200

    * path 'ratings/1'
    * param userId = 'token:v1:user1'
    * method get
    * status 200
    * match response == {rating: 4}

    * path 'ratings/1'
    * param userId = 'token:v1:missing'
    * method get
    * status 200
    * match response == {rating: null}

  Scenario: replacing a user's vote updates the aggregate without adding a voter
    * url backend
    * path 'ratings/1'
    * form field rating = 5
    * form field userId = 'token:v1:user1'
    * method put
    * status 200

    * path 'ratings/1'
    * form field rating = 3
    * form field userId = 'token:v1:user2'
    * method put
    * status 200

    * path 'ratings/1'
    * form field rating = 1
    * form field userId = 'token:v1:user1'
    * method put
    * status 200
    * match response == {id: "1", rating: 2, count: 2}

    * path 'ratings/1'
    * method get
    * status 200
    * match response == {id: "1", rating: 2, count: 2}

    * path 'ratings/1'
    * param userId = 'token:v1:user1'
    * method get
    * status 200
    * match response == {rating: 1}

    * path 'ratings/1'
    * param userId = 'token:v1:user2'
    * method get
    * status 200
    * match response == {rating: 3}
