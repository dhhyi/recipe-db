@parallel=false
Feature: Rating Progression

  Background:
    * def backend = java.lang.System.getenv('REST_API')
    * print 'using backend: ', backend
    * url backend

  Scenario: clearing database should succeed
    * def ratingsResetUrl = java.lang.System.getenv('RATINGS_RESET_URL')
    * if (ratingsResetUrl == null) ratingsResetUrl = 'http://ratings:8456/ratings'
    * assert ratingsResetUrl != ''
    * url ratingsResetUrl
    * method delete
    * status 204

  Scenario: database should be empty
    * path 'ratings'
    * method get
    * status 200
    * match response == []


  Scenario: should have no rating at the beginning
    * path 'ratings/1'
    * method get
    * status 200
    * match response == {id: "1", rating: 0, count: 0}

  Scenario: putting first rating should succeed
    * path 'ratings/1'
    * form field rating = 5
    * form field userId = 'token:v1:user1'
    * method put
    * status 200
    * match response == {id: "1", rating: 5, count: 1}

  Scenario: should have one rating
    * path 'ratings/1'
    * method get
    * status 200
    * match response == {id: "1", rating: 5, count: 1}

  Scenario: putting second rating should succeed
    * path 'ratings/1'
    * form field rating = 4
    * form field userId = 'token:v1:user2'
    * method put
    * status 200
    * match response == {id: "1", rating: 4.5, count: 2}

  Scenario: should have two ratings
    * path 'ratings/1'
    * method get
    * status 200
    * match response == {id: "1", rating: 4.5, count: 2}

  Scenario: putting third rating should succeed
    * path 'ratings/1'
    * form field rating = 3
    * form field userId = 'token:v1:user3'
    * method put
    * status 200
    * match response == {id: "1", rating: 4, count: 3}

  Scenario: should have three ratings
    * path 'ratings/1'
    * method get
    * status 200
    * match response == {id: "1", rating: 4, count: 3}

  Scenario: deleting one user's rating preserves the others and is idempotent
    * path 'ratings/1'
    * param userId = 'token:v1:user2'
    * method delete
    * status 200
    * match response == {id: "1", rating: 4, count: 2}

    * path 'ratings/1'
    * param userId = 'token:v1:user2'
    * method delete
    * status 200
    * match response == {id: "1", rating: 4, count: 2}

    * path 'ratings/1'
    * param userId = 'token:v1:user1'
    * method get
    * status 200
    * match response == {rating: 5}

    * path 'ratings/1'
    * param userId = 'token:v1:user3'
    * method get
    * status 200
    * match response == {rating: 3}

  Scenario: deleting a missing user's rating returns an empty aggregate
    * path 'ratings/missing'
    * param userId = 'token:v1:missing'
    * method delete
    * status 200
    * match response == {id: "missing", rating: 0, count: 0}
