Feature: Reset application data through private testing APIs

  Scenario: reset all application data
    * def ratingsResetUrl = java.lang.System.getenv('RATINGS_RESET_URL')
    * if (ratingsResetUrl == null) ratingsResetUrl = 'http://ratings:8456/ratings'
    * assert ratingsResetUrl != ''
    * url 'http://traefik:3000/recipes'
    * method delete
    * status 204
    * url ratingsResetUrl
    * method delete
    * status 204
    * url 'http://traefik:3000/images'
    * method delete
    * status 204
    * url 'http://traefik:3000/inspirations'
    * method delete
    * status 204
