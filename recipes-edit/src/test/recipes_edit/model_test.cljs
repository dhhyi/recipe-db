(ns recipes-edit.model-test
  (:require [cljs.test :refer [deftest is testing]]
            [recipes-edit.model :as model]))

(deftest parses-amount-and-unit
  (testing "single numeric word is an amount"
    (is (= ["250" "" false] (model/parse-amount-unit "250"))))
  (testing "single non-numeric word is a unit"
    (is (= ["" "Prise" false] (model/parse-amount-unit "Prise"))))
  (testing "the last word is the unit"
    (is (= ["1 1/2" "EL" false] (model/parse-amount-unit "1 1/2 EL"))))
  (testing "known fused units are split"
    (is (= ["1" "EL" false] (model/parse-amount-unit "1EL"))))
  (testing "the optional marker is detected"
    (is (= ["2" "TL" true] (model/parse-amount-unit "2 TL optional"))))
  (testing "optional marker alone"
    (is (= ["" "" true] (model/parse-amount-unit "optional")))))

(deftest normalizes-dynamic-rows
  (is (= [{:amount "2" :unit "EL" :name "Öl" :optional false}
          model/blank-ingredient]
         (model/normalize-ingredients
          [model/blank-ingredient
           {:amount "2" :unit "EL" :name "Öl" :optional false}])))
  (is (= ["https://example.com" ""]
         (model/normalize-inspirations ["" "https://example.com" ""])))
  (is (= ["" "https://example.com" ""]
         (model/edit-inspiration ["https://other.example" "https://example.com" ""] 0 "")))
  (is (= ["https://example.com" ""]
         (model/edit-inspiration ["https://example.com" "https://other.example" ""] 1 ""))))

(deftest builds-graphql-input
  (testing "includes inspirations when online or default"
    (is (= {:name "Suppe"
            :method nil
            :inspirations ["https://example.com"]
            :ingredients [{:name "Salz" :optional true :unit "Prise"}]}
           (model/form->input
            {:name "Suppe"
             :method ""
             :inspirations ["https://example.com" ""]
             :ingredients [{:amount "" :unit "Prise" :name "Salz" :optional true}
                           model/blank-ingredient]}))))
  (testing "omits inspirations when inspirations are offline"
    (is (= {:name "Suppe"
            :method nil
            :ingredients [{:name "Salz" :optional true :unit "Prise"}]}
           (model/form->input
            {:name "Suppe"
             :method ""
             :inspirations ["https://example.com" ""]
             :ingredients [{:amount "" :unit "Prise" :name "Salz" :optional true}
                           model/blank-ingredient]}
            {:inspirations-online false})))))

(deftest submits-partially-filled-ingredients
  (let [form {:name "Soup"
              :method ""
              :inspirations []
              :ingredients [{:name "" :amount "2" :unit "" :optional false}
                            {:name "" :amount "" :unit "g" :optional false}
                            {:name "" :amount "" :unit "" :optional true}
                            {:name " \t " :amount "3" :unit "ml" :optional true}
                            {:name "Salt" :amount "1" :unit "tl" :optional true}
                            {:name "Pepper" :amount "" :unit "" :optional false}
                            model/blank-ingredient]}
        input (model/form->input form)]
    (is (= [{:name "" :amount "2" :optional false}
            {:name "" :unit "g" :optional false}
            {:name "" :optional true}
            {:name " \t " :amount "3" :unit "ml" :optional true}
            {:name "Salt" :amount "1" :unit "tl" :optional true}
            {:name "Pepper" :optional false}]
           (:ingredients input)))
    (is (= [0 1 2 3 4 5] (model/submitted-ingredient-indexes (:ingredients form))))
    (is (= [] (:ingredients (model/form->input (assoc form :ingredients [])))))
    (is (= [] (:ingredients (model/form->input
                             (assoc form :ingredients [model/blank-ingredient])))))))

(deftest schema-validation-feedback
  (let [name-entry {:argumentName "value" :pointer "/name" :detail "Must not be empty."}
        amount-entry {:argumentName "value" :pointer "/ingredients/0/amount" :detail "Expected a string."}
        method-entry {:argumentName "value" :pointer "/method" :detail "Expected a string or null."}
        error {:message "Recipe validation failed."
               :extensions {:code "schema-validation-failed"
                            :errors [name-entry amount-entry method-entry]}}]
    (is (model/name-validation-error? error))
    (is (not (model/name-validation-error?
              {:extensions {:errors [(assoc name-entry :argumentName nil)]}})))
    (is (nil? (model/other-validation-message
               [(assoc-in error [:extensions :errors] [name-entry])])))
    (is (= "/ingredients/0/amount: Expected a string.; /method: Expected a string or null.; Other failure"
           (model/other-validation-message [error {:message "Other failure"}])))
    (is (= "/name: Must not be empty.; /ingredients/0/amount: Expected a string.; /method: Expected a string or null."
           (model/error-message [error])))
    (is (= "Recipe validation failed."
           (model/other-validation-message
            [(assoc-in error [:extensions :errors] [{:pointer "/other"}])])))
    (is (= "Recipe validation failed."
           (model/other-validation-message
            [(assoc-in error [:extensions :errors] [])])))))

(deftest inspiration-validation-maps-filtered-rows
  (let [rows ["" "https://" " " "http://bad" ""]
        errors [{:message "Invalid"
                 :extensions {:code "invalid-url"
                              :errors [{:argumentName "value" :pointer "/inspirations/0" :detail "First"}
                                       {:argumentName "value" :pointer "/inspirations/1" :detail "Second"}
                                       {:argumentName "value" :pointer "/inspirations/9" :detail "Unknown row"}
                                       {:argumentName "value" :pointer "/inspirations/01" :detail "Bad pointer"}
                                       {:argumentName "value" :pointer "/name" :detail "Name"}
                                       {:argumentName "value" :pointer "/method" :detail "Method"}]}}]]
    (is (= ["https://" "http://bad"]
           (:inspirations (model/form->input (assoc (model/blank-form) :inspirations rows)))))
    (is (= {1 ["First"] 3 ["Second"]}
           (model/inspiration-validation-errors errors rows)))
    (is (= "/inspirations/9: Unknown row; /inspirations/01: Bad pointer; /method: Method"
           (model/remaining-validation-message errors rows)))))

(deftest unmapped-and-other-argument-locations-remain-visible
  (let [errors [{:message "Invalid"
                 :extensions {:code "other"
                              :errors [{:argumentName nil :pointer "/name" :detail "Unmapped name"}
                                       {:argumentName "other" :pointer "/inspirations/0" :detail "Other argument"}
                                       {:argumentName nil :formParameter "rating" :detail "Bad rating"}
                                       {:argumentName nil :queryParameter "cropWidth" :detail "Bad width"}
                                       {:argumentName "imageIds" :detail "Bad order"}
                                       {:pointer "/name" :detail "Missing argument name"}]}}]
        feedback (model/ingredient-validation-feedback errors [] [] ["https://bad"])]
    (is (not (model/name-validation-error? (first errors))))
    (is (= {} (model/inspiration-validation-errors errors ["https://bad"])))
    (is (= {} (:ingredient-errors feedback)))
    (is (= "/name: Unmapped name; /inspirations/0: Other argument; rating: Bad rating; cropWidth: Bad width; imageIds: Bad order; /name: Missing argument name"
           (:message feedback)))))

(deftest dirty-compares-forms
  (testing "identical forms are not dirty"
    (let [form {:name "Soup" :method "Mix" :ingredients [] :inspirations []}]
      (is (not (model/dirty? form form)))))

  (testing "different names are dirty"
    (let [form1 {:name "Soup" :method "Mix" :ingredients [] :inspirations []}
          form2 {:name "Stew" :method "Mix" :ingredients [] :inspirations []}]
      (is (model/dirty? form1 form2))))

  (testing "different methods are dirty"
    (let [form1 {:name "Soup" :method "Mix" :ingredients [] :inspirations []}
          form2 {:name "Soup" :method "Blend" :ingredients [] :inspirations []}]
      (is (model/dirty? form1 form2))))

  (testing "ignores trailing blank ingredient rows"
    (let [form1 {:name "Soup" :method "Mix"
                 :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional false}
                               model/blank-ingredient]
                 :inspirations []}
          form2 {:name "Soup" :method "Mix"
                 :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional false}]
                 :inspirations []}]
      (is (not (model/dirty? form1 form2)))))

  (testing "graphql nil amount/unit normalized to blank string"
    (let [form1 {:name "Soup" :method "Mix"
                 :ingredients [{:name "Salt" :amount nil :unit nil :optional false}
                               model/blank-ingredient]
                 :inspirations []}
          form2 {:name "Soup" :method "Mix"
                 :ingredients [{:name "Salt" :amount "" :unit "" :optional false}
                               model/blank-ingredient]
                 :inspirations []}]
      (is (not (model/dirty? form1 form2)))))

  (testing "graphql loaded ingredient edited then exact undo is clean"
    (let [baseline (model/recipe->form {:name "Soup"
                                        :method "Boil"
                                        :ingredients [{:name "Salt" :amount nil :unit nil :optional false}]})
          form-after-edit {:name "Soup" :method "Boil"
                           :ingredients [{:name "Salt" :amount "2" :unit "tl" :optional false}
                                         model/blank-ingredient]
                           :inspirations (model/normalize-inspirations [])}
          form-after-undo {:name "Soup" :method "Boil"
                           :ingredients [{:name "Salt" :amount "" :unit "" :optional false}
                                         model/blank-ingredient]
                           :inspirations (model/normalize-inspirations [])}]
      (is (model/dirty? form-after-edit baseline))
      (is (not (model/dirty? form-after-undo baseline)))))

  (testing "nil optional normalized to false"
    (let [form1 {:name "Soup" :method "Mix"
                 :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional nil}
                               model/blank-ingredient]
                 :inspirations []}
          form2 {:name "Soup" :method "Mix"
                 :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional false}
                               model/blank-ingredient]
                 :inspirations []}]
      (is (not (model/dirty? form1 form2)))))

  (testing "ignores trailing blank inspiration rows"
    (let [form1 {:name "Soup" :method "Mix"
                 :ingredients []
                 :inspirations ["https://example.com" ""]}
          form2 {:name "Soup" :method "Mix"
                 :ingredients []
                 :inspirations ["https://example.com"]}]
      (is (not (model/dirty? form1 form2)))))

  (testing "different ingredients are dirty"
    (let [form1 {:name "Soup" :method "Mix"
                 :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional false}
                               model/blank-ingredient]
                 :inspirations []}
          form2 {:name "Soup" :method "Mix"
                 :ingredients [{:name "Pepper" :amount "1" :unit "tl" :optional false}
                               model/blank-ingredient]
                 :inspirations []}]
      (is (model/dirty? form1 form2))))

  (testing "different inspirations are dirty"
    (let [form1 {:name "Soup" :method "Mix"
                 :ingredients []
                 :inspirations ["https://a.com" ""]}
          form2 {:name "Soup" :method "Mix"
                 :ingredients []
                 :inspirations ["https://b.com" ""]}]
      (is (model/dirty? form1 form2))))

  (testing "empty optional field differs from present"
    (let [form1 {:name "Soup" :method "Mix"
                 :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional false}
                               model/blank-ingredient]
                 :inspirations []}
          form2 {:name "Soup" :method "Mix"
                 :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional true}
                               model/blank-ingredient]
                 :inspirations []}]
      (is (model/dirty? form1 form2)))))

(deftest recipe-to-form-round-trip
  (testing "converts recipe to form and back"
    (let [recipe {:name "Soup"
                  :method "Boil"
                  :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional false}
                                {:name "Pepper" :amount "2" :unit "tl" :optional true}]
                  :inspirations [{:url "https://a.com"}
                                 {:url "https://b.com"}]}
          form (model/recipe->form recipe)
          input (model/form->input form {:inspirations-online true})]
      (is (= "Soup" (:name input)))
      (is (= "Boil" (:method input)))
      (is (= 2 (count (:ingredients input))))
      (is (= 2 (count (:inspirations input)))))))
