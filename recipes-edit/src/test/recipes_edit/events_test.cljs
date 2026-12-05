(ns recipes-edit.events-test
  (:require [cljs.test :refer [deftest is testing]]
            [re-frame.registrar :as registrar]
            [re-graph.core :as re-graph]
            [recipes-edit.events :as events]
            [recipes-edit.model :as model]))

(defn- event-effects [db event]
  (let [interceptors (registrar/get-handler :event (first event))]
    (is (some? interceptors) (str "expected registered handler for " (first event)))
    (-> ((:before (last interceptors))
         {:coeffects {:db db :event event}
          :effects {}})
        :effects)))

(defn- event-db [db event]
  (:db (event-effects db event)))

(deftest initialize-event-preserves-re-graph-and-sets-blank-baseline
  (let [state {:re-graph {:default {:http {:url "/graphql"}}}}
        effects (event-effects state [::events/initialize {:page :new}])
        db (:db effects)]
    (is (= (:re-graph state) (:re-graph db)))
    (is (= :idle (:status db)))
    (is (= (:form db) (:baseline db)))
    (is (= [[::re-graph/query
             {:id :my-capabilities
              :query events/capabilities-query
              :callback [::events/capabilities-loaded]}]
            [::re-graph/query
             {:id :service-online
              :query events/service-online-query
              :callback [::events/service-online-loaded]}]]
           (:dispatch-n effects)))))

(deftest initialize-event-for-edit-queries-recipe
  (let [effects (event-effects {} [::events/initialize {:page :edit :id "123"}])
        db (:db effects)]
    (is (= :loading (:status db)))
    (is (= {:page :edit :id "123"} (:route db)))
    (is (= [[::re-graph/query
             {:id :my-capabilities
              :query events/capabilities-query
              :callback [::events/capabilities-loaded]}]
            [::re-graph/query
             {:id :recipe
              :query events/recipe-query
              :variables {:id "123"}
              :callback [::events/recipe-loaded]}]]
           (:dispatch-n effects)))))

(deftest capabilities-control-editor-access
  (doseq [[role can-manage expected]
          [["anonymous" false :authentication-required]
           ["member" false :forbidden]
           ["owner" true :allowed]]]
    (let [db (event-db (events/initial-db {:page :new})
                       [::events/capabilities-loaded
                        {:response {:data {:myCapabilities {:role role
                                                            :canManageRecipes can-manage}}
                                    :errors []}}])]
      (is (= expected (:authorization db)) role)))
  (let [db (event-db (events/initial-db {:page :new})
                     [::events/capabilities-loaded
                      {:response {:errors [{:message "Authentication required"
                                            :extensions {:code "authentication-required"}}]}}])]
    (is (= :authentication-required (:authorization db))))
  (let [db (event-db (events/initial-db {:page :new})
                     [::events/capabilities-loaded
                      {:response {:data {:maintenance true
                                         :myCapabilities {:role "anonymous"
                                                          :canManageRecipes false}}
                                  :errors []}}])]
    (is (= :maintenance (:authorization db)))))

(deftest maintenance-mode-save-error-shows-maintenance-without-retrying
  (let [db {:status :saving
            :route {:page :new}
            :authorization :allowed
            :form (assoc (model/blank-form) :name "Soup")
            :baseline (model/blank-form)}
        effects (event-effects db [::events/saved
                                   {:response {:data {:createRecipe nil}
                                               :errors [{:message "Maintenance active"
                                                         :extensions {:code "maintenance-mode"
                                                                      :status 503}}]}}])]
    (is (= :maintenance (get-in effects [:db :authorization])))
    (is (empty? (:dispatch effects)))
    (is (= {} (event-effects (:db effects) [::events/save])))))

(deftest normalizes-graphql-response-keys
  (is (= {:data {:createRecipe nil}
          :errors [{:message "Missing field value for name"
                    :extensions {:code "required-field" :field "name"}}]}
         (events/normalize-response
          {"data" {"createRecipe" nil}
           "errors" [{"message" "Missing field value for name"
                      "extensions" {"code" "required-field" "field" "name"}}]}))))

(deftest recipe-loaded-success-updates-form-and-baseline
  (let [db {:status :loading
            :route {:page :edit :id "123"}}
        effects (event-effects db [::events/recipe-loaded
                                   {:response {:data {:recipe {:id "123" :name "Soup"
                                                               :method "Boil"
                                                               :ingredients []
                                                               :inspirations []}
                                                      :inspirationsOnline true}
                                               :errors []}}])
        next-db (:db effects)]
    (is (= :idle (:status next-db)))
    (is (= "Soup" (get-in next-db [:form :name])))
    (is (= (:form next-db) (:baseline next-db)))
    (is (true? (:inspirations-online next-db)))))

(deftest recipe-loaded-keeps-core-data-on-inspirations-outage
  (let [db {:status :loading
            :route {:page :edit :id "123"}}
        next-db (event-db db [::events/recipe-loaded
                              {:response {:data {:recipe {:id "123" :name "Soup"
                                                          :method "Boil"
                                                          :ingredients []
                                                          :inspirations nil}
                                                 :inspirationsOnline true}
                                          :errors [{:message "inspirations service is unavailable"
                                                    :path ["recipe" "inspirations"]
                                                    :extensions {:code "service-unavailable"
                                                                 :status 503
                                                                 :service "inspirations"}}]}}])]
    (is (= :idle (:status next-db)))
    (is (= "Soup" (get-in next-db [:form :name])))
    (is (= (model/normalize-inspirations []) (get-in next-db [:form :inspirations])))
    (is (false? (:inspirations-online next-db)))
    (is (= (:form next-db) (:baseline next-db)))))

(deftest recipe-loaded-does-not-ignore-discovery-or-application-errors
  (doseq [error [{:message "Traefik unavailable"
                  :path ["inspirationsOnline"]
                  :extensions {:code "service-unavailable" :status 503 :service "traefik"}}
                 {:message "Invalid inspirations"
                  :path ["recipe" "inspirations"]
                  :extensions {:code "invalid-inspirations" :status 400 :service "inspirations"}}]]
    (let [next-db (event-db {:status :loading
                             :route {:page :edit :id "123"}}
                            [::events/recipe-loaded
                             {:response {:data {:recipe {:name "Soup"}}
                                         :errors [error]}}])]
      (is (= :error (:status next-db)))
      (is (some? (get-in next-db [:feedback :message]))))))

(deftest set-name-clears-success-feedback-when-form-becomes-dirty
  (let [baseline {:name "Soup"
                  :method "Boil"
                  :ingredients (model/normalize-ingredients [])
                  :inspirations (model/normalize-inspirations [])}
        db {:status :idle
            :form baseline
            :baseline baseline
            :feedback {:kind :success :message "Gespeichert"}}
        next-db (event-db db [::events/set-name "Soup 2"])]
    (is (= "Soup 2" (get-in next-db [:form :name])))
    (is (nil? (:feedback next-db)))))

(deftest edit-events-are-ignored-while-saving
  (let [db {:status :saving
            :name-error? true
            :feedback {:kind :success :message "Gespeichert"}
            :form {:name "Soup"
                   :method "Boil"
                   :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional false}
                                 model/blank-ingredient]
                   :inspirations ["https://a.example" ""]}
            :baseline {:name "Soup"
                       :method "Boil"
                       :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional false}
                                     model/blank-ingredient]
                       :inspirations ["https://a.example" ""]}}
        events [[::events/set-name "Stew"]
                [::events/set-method "Mix"]
                [::events/set-inspiration 0 "https://b.example"]
                [::events/set-ingredient-name 0 "Pepper"]
                [::events/set-ingredient-amount-unit 0 "2 EL"]
                [::events/remove-ingredient 0]
                [::events/discard]]]
    (doseq [event events]
      (is (= db (event-db db event)) (str "expected no-op for " event)))))

(deftest optional-quantity-before-ingredient-name
  (let [baseline (model/blank-form)
        initial {:status :idle
                 :route {:page :new}
                 :authorization :allowed
                 :inspirations-online true
                 :form (assoc baseline :name "Soup")
                 :baseline baseline}
        typed (reduce (fn [db character]
                        (let [value (str (model/format-amount-unit
                                          (get-in db [:form :ingredients 0]))
                                         character)
                              next-db (event-db db [::events/set-ingredient-amount-unit 0 value])
                              rows (get-in next-db [:form :ingredients])]
                          (is (= 2 (count rows)) value)
                          (is (= "" (:name (first rows))) value)
                          (is (= (if (= value "Optional") "optional" value)
                                 (model/format-amount-unit (first rows)))
                              value)
                          next-db))
                      initial
                      "Optional")
        named (event-db typed [::events/set-ingredient-name 0 "Salt"])
        ingredient (get-in named [:form :ingredients 0])
        effects (event-effects named [::events/save])]
    (is (= {:name "Salt" :amount "" :unit "" :optional true} ingredient))
    (is (= "optional" (model/format-amount-unit ingredient)))
    (is (= [{:name "Salt" :optional true}]
           (get-in effects [:dispatch 1 :variables :input :ingredients])))))

(deftest save-event-guards-and-builds-mutation-request
  (testing "no-op when state is not saveable"
    (doseq [status [:saving :loading :not-found :error :outcome-unknown]]
      (let [db {:status status
                :route {:page :new}
                :authorization :allowed
                :form {:name "Soup" :method "Boil" :ingredients [] :inspirations []}
                :baseline {:name "" :method "" :ingredients [] :inspirations []}}]
        (is (= {} (event-effects db [::events/save])))))
    (let [db {:status :idle
              :route {:page :new}
              :form {:name "Soup" :method "Boil" :ingredients [] :inspirations []}
              :baseline {:name "Soup" :method "Boil" :ingredients [] :inspirations []}}]
      (is (= {} (event-effects db [::events/save])))))
  (testing "dirty create builds create mutation and enters saving"
    (let [db {:status :idle
              :route {:page :new}
              :authorization :allowed
              :inspirations-online true
              :form {:name "Soup"
                     :method "Boil"
                     :ingredients (model/normalize-ingredients [])
                     :inspirations (model/normalize-inspirations [])}
              :baseline (model/blank-form)}
          effects (event-effects db [::events/save])]
      (is (= :saving (get-in effects [:db :status])))
      (is (= [::re-graph/mutate
              {:query events/create-mutation
               :variables {:input (model/form->input (:form db) {:inspirations-online true})}
               :callback [::events/saved]}]
             (:dispatch effects)))))
  (testing "dirty update includes id and update mutation"
    (let [db {:status :idle
              :route {:page :edit :id "123"}
              :authorization :allowed
              :inspirations-online false
              :form {:name "Soup"
                     :method "Boil"
                     :ingredients (model/normalize-ingredients [])
                     :inspirations (model/normalize-inspirations [])}
              :baseline (model/blank-form)}
          effects (event-effects db [::events/save])]
      (is (= events/update-mutation (get-in effects [:dispatch 1 :query])))
      (is (= "123" (get-in effects [:dispatch 1 :variables :id]))))))

(deftest saved-event-create-success-updates-route-baseline-and-replace-effect
  (let [form {:name "Soup"
              :method "Boil"
              :ingredients (model/normalize-ingredients [])
              :inspirations (model/normalize-inspirations [])}
        baseline (model/blank-form)
        db {:status :saving
            :route {:page :new}
            :authorization :allowed
            :form form
            :baseline baseline}
        effects (event-effects db [::events/saved
                                   {:response {:data {:createRecipe {:id "321" :name "Soup" :method "Boil"
                                                                     :ingredients [] :inspirations []}}
                                               :errors []}}])
        next-db (:db effects)
        edited (event-db next-db [::events/set-method "Simmer"])
        next-save (event-effects edited [::events/save])]
    (is (= :idle (:status next-db)))
    (is (= {:page :edit :id "321"} (:route next-db)))
    (is (= form (:baseline next-db)))
    (is (= {:kind :success :message "Gespeichert"} (:feedback next-db)))
    (is (= "/edit/321" (::events/replace-url effects)))
    (is (= events/update-mutation (get-in next-save [:dispatch 1 :query])))
    (is (= "321" (get-in next-save [:dispatch 1 :variables :id])))))

(deftest successful-save-synchronizes-form-and-baseline
  (doseq [[page operation] [[:new :createRecipe] [:edit :updateRecipe]]]
    (let [form (assoc (model/blank-form)
                      :name "  Soup  "
                      :method "submitted"
                      :inspirations ["https://example.com/entered" ""]
                      :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional true}
                                    model/blank-ingredient])
          recipe {:id "321" :name "Soup" :method "saved"
                  :ingredients [{:name "Salt" :amount "1" :unit "tl" :optional true}]
                  :inspirations [{:url "https://example.com/saved"}]}
          db {:status :saving :route {:page page :id "321"} :form form
              :baseline (model/blank-form) :inspirations-online true}
          saved (event-db db [::events/saved {:response {:data {operation recipe} :errors []}}])
          expected (model/recipe->form recipe)
          edited (event-db saved [::events/set-name "Unsaved"])
          discarded (event-db edited [::events/discard])]
      (is (= expected (:form saved)) (str page))
      (is (= (:form saved) (:baseline saved)) (str page))
      (is (not (model/dirty? (:form saved) (:baseline saved))) (str page))
      (is (= expected (:form discarded)) (str page)))))

(deftest successful-save-preserves-unsubmitted-offline-inspirations
  (let [baseline (assoc (model/blank-form) :name "Soup"
                        :inspirations ["https://example.com/saved" ""])
        form (assoc baseline :name "  Stew  ")
        db {:status :saving :route {:page :edit :id "321"} :form form
            :baseline baseline :inspirations-online false}
        saved (event-db db [::events/saved
                            {:response {:data {:updateRecipe {:id "321" :name "Stew"
                                                              :method nil :ingredients []
                                                              :inspirations [{:url "https://example.com/saved"}]}}}}])]
    (is (= "Stew" (get-in saved [:form :name])))
    (is (= (:inspirations form) (get-in saved [:form :inspirations])))
    (is (= (:form saved) (:baseline saved)))
    (is (not (model/dirty? (:form saved) (:baseline saved))))))

(deftest successful-save-uses-returned-inspirations-when-availability-is-stale
  (let [baseline (assoc (model/blank-form) :name "Soup"
                        :inspirations ["https://example.com/old" ""])
        saved (event-db {:status :saving :route {:page :edit :id "321"}
                         :form (assoc baseline :name "Stew") :baseline baseline
                         :inspirations-online false}
                        [::events/saved
                         {:response {:data {:updateRecipe {:id "321" :name "Stew" :method nil
                                                           :ingredients []
                                                           :inspirations [{:url "https://example.com/current"}]}}}}])]
    (is (= ["https://example.com/current" ""] (get-in saved [:form :inspirations])))
    (is (= (:form saved) (:baseline saved)))))

(deftest successful-save-does-not-mark-offline-inspiration-edits-as-saved
  (let [baseline (assoc (model/blank-form) :name "Soup")
        form (assoc baseline :name "  Stew  " :inspirations ["https://example.com" ""])
        saved (event-db {:status :saving :route {:page :edit :id "321"} :form form
                         :baseline baseline :inspirations-online false}
                        [::events/saved
                         {:response {:data {:updateRecipe {:id "321" :name "Stew"
                                                           :method nil :ingredients []
                                                           :inspirations []}}}}])]
    (is (= "Stew" (get-in saved [:form :name])))
    (is (= (:inspirations form) (get-in saved [:form :inspirations])))
    (is (= (:inspirations baseline) (get-in saved [:baseline :inspirations])))
    (is (model/dirty? (:form saved) (:baseline saved)))
    (is (= :error (get-in saved [:feedback :kind])))))

(deftest saved-mutation-with-nested-read-failure-retains-input-and-created-id
  (doseq [[page operation] [[:new :createRecipe] [:edit :updateRecipe]]]
    (let [baseline (model/blank-form)
          form (assoc baseline :name "  Soup  " :inspirations ["https://example.com" ""])
          db {:status :saving :route {:page page :id "321"} :form form
              :baseline baseline :inspirations-online true}
          effects (event-effects db [::events/saved
                                     {:response {:data {operation {:id "321" :name "Soup"
                                                                   :method nil :ingredients [] :inspirations nil}}
                                                 :errors [{:message "Inspirations unavailable"
                                                           :path [(name operation) "inspirations"]}]}}])
          saved (:db effects)]
      (is (= "Soup" (get-in saved [:form :name])) (str page))
      (is (= (:inspirations form) (get-in saved [:form :inspirations])) (str page))
      (is (= "Soup" (get-in saved [:baseline :name])) (str page))
      (is (= (:inspirations baseline) (get-in saved [:baseline :inspirations])) (str page))
      (is (= {:page :edit :id "321"} (:route saved)) (str page))
      (is (true? (:save-failed? saved)) (str page))
      (is (re-find #"recipe was saved" (get-in saved [:feedback :message])) (str page))
      (is (= (when (= :new page) "/edit/321") (::events/replace-url effects)) (str page))
      (is (= events/update-mutation (get-in (event-effects (assoc saved :authorization :allowed)
                                                           [::events/save])
                                            [:dispatch 1 :query])) (str page)))))

(deftest saved-event-partial-create-opens-the-confirmed-recipe
  (let [db {:status :saving
            :route {:page :new}
            :form (model/blank-form)
            :baseline (model/blank-form)}
        effects (event-effects db [::events/saved
                                   {:response {:data {:createRecipe nil}
                                               :errors [{:message "inspirations unavailable"
                                                         :extensions {:recipeId "321"
                                                                      :completedSteps ["recipe-created"]
                                                                      :outcome "partial"}}]}}])
        next-db (:db effects)]
    (is (= :loading (:status next-db)))
    (is (= {:page :edit :id "321"} (:route next-db)))
    (is (true? (:save-failed? next-db)))
    (is (re-find #"recipe-created" (get-in next-db [:feedback :message])))
    (is (= [::re-graph/query
            {:id :recipe
             :query events/recipe-query
             :variables {:id "321"}
             :callback [::events/recipe-loaded]}]
           (:dispatch effects)))
    (is (= "/edit/321" (::events/replace-url effects)))))

(deftest saved-event-partial-update-reloads-confirmed-recipe-state
  (let [db {:status :saving
            :route {:page :edit :id "321"}
            :form (model/blank-form)
            :baseline (model/blank-form)}
        effects (event-effects db [::events/saved
                                   {:response {:data {:updateRecipe nil}
                                               :errors [{:message "recipe update failed"
                                                         :extensions {:recipeId "321"
                                                                      :completedSteps ["inspirations-updated"]
                                                                      :outcome "partial"
                                                                      :code "schema-validation-failed"
                                                                      :errors [{:pointer "/name" :detail "Name required."}
                                                                               {:pointer "/method" :detail "Invalid method."}]}}]}}])
        next-db (:db effects)]
    (is (= :recovering (:status next-db)))
    (is (= {:page :edit :id "321"} (:route next-db)))
    (is (re-find #"inspirations-updated" (get-in next-db [:feedback :message])))
    (is (re-find #"/name: Name required\." (get-in next-db [:feedback :message])))
    (is (re-find #"/method: Invalid method\." (get-in next-db [:feedback :message])))
    (is (= [::re-graph/query
            {:id :recipe
             :query events/recipe-query
             :variables {:id "321"}
             :callback [::events/recipe-loaded]}]
           (:dispatch effects)))
    (is (nil? (::events/replace-url effects)))))

(deftest partial-validation-reload-retains-unsaved-recipe
  (let [baseline (assoc (model/blank-form) :name "Old" :method "Old method"
                        :inspirations ["https://old.example" ""])
        form (assoc baseline :name "" :method "New method"
                    :inspirations ["https://new.example" ""]
                    :ingredients [{:name "" :amount "2" :unit "g" :optional false}
                                  model/blank-ingredient])
        db (assoc (events/initial-db {:page :edit :id "321"})
                  :status :idle :authorization :allowed :inspirations-online true
                  :form form :baseline baseline)
        saving (:db (event-effects db [::events/save]))
        partial (event-db saving [::events/saved
                                  {:response {:errors [{:message "invalid"
                                                        :extensions {:recipeId "321"
                                                                     :completedSteps ["inspirations-updated"]
                                                                     :code "schema-validation-failed"
                                                                     :errors [{:pointer "/name" :detail "required"}
                                                                              {:pointer "/ingredients/0/name" :detail "required"}
                                                                              {:pointer "/method" :detail "bad method"}]}}]}}])
        loaded (event-db partial [::events/recipe-loaded
                                  {:response {:data {:recipe {:name "Old" :method "Old method"
                                                              :ingredients []
                                                              :inspirations [{:url "https://new.example"}]}
                                                     :inspirationsOnline true}}}])
        failed (event-db partial [::events/recipe-loaded {:response {:errors [{:message "network down"}]}}])]
    (is (= :recovering (:status partial)))
    (is (= {} (event-effects partial [::events/save])))
    (is (= partial (event-db partial [::events/set-ingredient-name 0 "Salt"])))
    (is (true? (:name-error? partial)))
    (is (= {0 {:name ["Zutat darf nicht leer sein."]}} (:ingredient-errors partial)))
    (is (= :idle (:status loaded)))
    (is (= form (:form loaded)))
    (is (= (assoc baseline :inspirations ["https://new.example" ""]) (:baseline loaded)))
    (is (= (:ingredient-errors partial) (:ingredient-errors loaded)))
    (is (true? (:name-error? loaded)))
    (is (re-find #"inspirations-updated" (get-in loaded [:feedback :message])))
    (is (re-find #"/method: bad method" (get-in loaded [:feedback :message])))
    (is (model/dirty? (:form loaded) (:baseline loaded)))
    (is (nil? (:preserve-recipe-on-reload? loaded)))
    (is (= :idle (:status failed)))
    (is (= form (:form failed)))
    (is (= (:ingredient-errors partial) (:ingredient-errors failed)))
    (is (re-find #"network down" (get-in failed [:feedback :message])))))

(deftest saved-event-unknown-create-outcome-prevents-blind-retry
  (let [db {:status :saving
            :route {:page :new}
            :form (model/blank-form)
            :baseline (model/blank-form)}
        next-db (event-db db [::events/saved
                              {:response {:data {:createRecipe nil}
                                          :errors [{:message "recipe service failed"
                                                    :extensions {:code "downstream-request-failed"
                                                                 :status 500
                                                                 :service "recipes"
                                                                 :outcome "unknown"}}]}}])]
    (is (= :outcome-unknown (:status next-db)))
    (is (re-find #"Do not retry" (get-in next-db [:feedback :message])))
    (is (= {} (event-effects next-db [::events/save])))))

(deftest saved-event-unknown-update-reloads-the-current-recipe
  (let [db {:status :saving
            :route {:page :edit :id "321"}
            :form (model/blank-form)
            :baseline (model/blank-form)}
        effects (event-effects db [::events/saved
                                   {:response {:data {:updateRecipe nil}
                                               :errors [{:message "recipe service failed"
                                                         :extensions {:code "downstream-request-failed"
                                                                      :status 500
                                                                      :service "recipes"
                                                                      :outcome "unknown"}}]}}])]
    (is (= :loading (get-in effects [:db :status])))
    (is (= [::re-graph/query
            {:id :recipe
             :query events/recipe-query
             :variables {:id "321"}
             :callback [::events/recipe-loaded]}]
           (:dispatch effects)))))

(deftest saved-event-validation-errors-preserve-form-and-baseline
  (let [form {:name ""
              :method "Boil"
              :ingredients (model/normalize-ingredients [])
              :inspirations (model/normalize-inspirations [])}
        baseline {:name "Soup"
                  :method "Boil"
                  :ingredients (model/normalize-ingredients [])
                  :inspirations (model/normalize-inspirations [])}
        db {:status :saving
            :route {:page :new}
            :form form
            :baseline baseline}
        name-error-effects (event-effects db [::events/saved
                                              {:response {:data {:createRecipe nil}
                                                          :errors [{:message "Name fehlt"
                                                                    :extensions {:code "schema-validation-failed"
                                                                                 :errors [{:pointer "/name" :detail "Name fehlt"}]}}]}}])
        name-error-db (:db name-error-effects)
        multi-error-db (event-db db [::events/saved
                                     {:response {:data {:createRecipe nil}
                                                 :errors [{:message "Recipe validation failed."
                                                           :extensions {:code "schema-validation-failed"
                                                                        :errors [{:pointer "/name" :detail "Name fehlt"}
                                                                                 {:pointer "/ingredients/0/amount" :detail "Expected a string."}
                                                                                 {:pointer "/method" :detail "Invalid method."}]}}
                                                          {:message "Another failure"}]}}])
        gql-error-effects (event-effects db [::events/saved
                                             {:response {:data {:createRecipe nil}
                                                         :errors [{:message "Invalid ingredient"}]}}])
        gql-error-db (:db gql-error-effects)]
    (is (= form (:form name-error-db)))
    (is (= baseline (:baseline name-error-db)))
    (is (true? (:name-error? name-error-db)))
    (is (nil? (:feedback name-error-db)))
    (is (= form (:form multi-error-db)))
    (is (= baseline (:baseline multi-error-db)))
    (is (true? (:name-error? multi-error-db)))
    (is (= {:kind :error :message "/ingredients/0/amount: Expected a string.; /method: Invalid method.; Another failure"}
           (:feedback multi-error-db)))
    (is (= form (:form gql-error-db)))
    (is (= baseline (:baseline gql-error-db)))
    (is (= {:kind :error :message "Invalid ingredient"} (:feedback gql-error-db)))))

(deftest ingredient-validation-follows-submitted-rows
  (let [form (assoc (model/blank-form) :name "Soup"
                    :ingredients [{:name "" :amount "2" :unit "" :optional false}
                                  model/blank-ingredient
                                  {:name "Pepper" :amount "1" :unit "g" :optional false}
                                  model/blank-ingredient])
        db (assoc (events/initial-db {:page :new})
                  :authorization :allowed :form form)
        saving (:db (event-effects db [::events/save]))
        errors [{:message "Validation failed"
                 :extensions {:code "schema-validation-failed"
                              :errors [{:pointer "/name" :detail "Name"}
                                       {:pointer "/ingredients/0/name" :detail "too short"}
                                       {:pointer "/ingredients/1/amount" :detail "bad amount"}
                                       {:pointer "/ingredients/1/unit" :detail "bad unit"}
                                       {:pointer "/ingredients/1/name" :detail "bad name"}
                                       {:pointer "/ingredients/7/name" :detail "unmapped"}
                                       {:pointer "/method" :detail "bad method"}]}}]
        failed (event-db saving [::events/saved {:response {:errors errors}}])]
    (is (= [0 2] (:submitted-ingredient-indexes saving)))
    (is (= form (:form failed)))
    (is (:name-error? failed))
    (is (= {0 {:name ["Zutat darf nicht leer sein."]}
            2 {:name ["bad name"] :amount-unit ["bad amount" "bad unit"]}}
           (:ingredient-errors failed)))
    (is (= "/ingredients/7/name: unmapped; /method: bad method"
           (get-in failed [:feedback :message])))
    (is (= {2 {:name ["bad name"] :amount-unit ["bad amount" "bad unit"]}}
           (:ingredient-errors (event-db failed [::events/set-ingredient-name 0 "Carrot"]))))
    (is (= {0 {:name ["Zutat darf nicht leer sein."]}
            2 {:name ["bad name"] :amount-unit ["bad amount" "bad unit"]}}
           (:ingredient-errors (event-db failed [::events/set-ingredient-amount-unit 0 "3 g"]))))
    (is (= {0 {:name ["bad name"] :amount-unit ["bad amount" "bad unit"]}}
           (:ingredient-errors (event-db failed [::events/remove-ingredient 0]))))
    (is (= {} (:ingredient-errors (event-db failed [::events/discard]))))))

(deftest editing-last-character-keeps-the-focused-row
  (let [form (assoc (model/blank-form) :name "Soup"
                    :ingredients [{:name "A" :amount "" :unit "" :optional false}
                                  {:name "Pepper" :amount "" :unit "" :optional false}
                                  model/blank-ingredient])
        db (assoc (events/initial-db {:page :new}) :form form)
        cleared (event-db db [::events/set-ingredient-name 0 ""])
        typed (event-db cleared [::events/set-ingredient-name 0 "B"])]
    (is (= ["" "Pepper" ""] (mapv :name (get-in cleared [:form :ingredients]))))
    (is (= ["B" "Pepper" ""] (mapv :name (get-in typed [:form :ingredients]))))))

(deftest saved-event-update-success-requires-update-recipe-id
  (let [form {:name "Soup updated"
              :method "Boil"
              :ingredients (model/normalize-ingredients [])
              :inspirations (model/normalize-inspirations [])}
        baseline {:name "Soup"
                  :method "Boil"
                  :ingredients (model/normalize-ingredients [])
                  :inspirations (model/normalize-inspirations [])}
        db {:status :saving
            :route {:page :edit :id "123"}
            :form form
            :baseline baseline}
        success-db (:db (event-effects db [::events/saved
                                           {:response {:data {:updateRecipe {:id "123" :name "Soup updated"
                                                                             :method "Boil" :ingredients [] :inspirations []}}
                                                       :errors []}}]))
        failure-db (:db (event-effects db [::events/saved
                                           {:response {:data {:updateRecipe nil}
                                                       :errors []}}]))]
    (is (= form (:baseline success-db)))
    (is (= {:kind :success :message "Gespeichert"} (:feedback success-db)))
    (is (= baseline (:baseline failure-db)))
    (is (true? (:save-failed? failure-db)))
    (is (= {:kind :error :message "Save failed"} (:feedback failure-db)))))

(deftest discard-restores-baseline-and-clears-feedback
  (let [db {:status :idle
            :form {:name "Modified"
                   :method "Changed"
                   :ingredients (model/normalize-ingredients
                                 [{:name "Pepper" :amount "2" :unit "g" :optional false}])
                   :inspirations (model/normalize-inspirations [])}
            :baseline {:name "Original"
                       :method "Original"
                       :ingredients (model/normalize-ingredients
                                     [{:name "Salt" :amount "1" :unit "g" :optional true}])
                       :inspirations (model/normalize-inspirations [])}
            :name-error? true
            :save-failed? true
            :feedback {:kind :error :message "x"}}
        next-db (event-db db [::events/discard])]
    (is (= (:baseline db) (:form next-db)))
    (is (false? (:name-error? next-db)))
    (is (false? (:save-failed? next-db)))
    (is (nil? (:feedback next-db)))))

(deftest discard-restores-latest-successful-baseline-after-multiple-saves
  (let [make-form (fn [name]
                    {:name name
                     :method "Boil"
                     :ingredients (model/normalize-ingredients [])
                     :inspirations (model/normalize-inspirations [])})
        initial-form (make-form "Original")
        first-save-form (make-form "First save")
        start-db {:status :saving
                  :authorization :allowed
                  :route {:page :edit :id "123"}
                  :form first-save-form
                  :baseline initial-form}
        first-saved-db (:db (event-effects start-db [::events/saved
                                                     {:response {:data {:updateRecipe {:id "123" :name "First save"
                                                                                       :method "Boil" :ingredients [] :inspirations []}}
                                                                 :errors []}}]))
        after-second-edit (event-db first-saved-db [::events/set-name "Second save"])
        second-save-effects (event-effects after-second-edit [::events/save])
        second-saving-db (:db second-save-effects)
        second-saved-db (:db (event-effects second-saving-db [::events/saved
                                                              {:response {:data {:updateRecipe {:id "123" :name "Second save"
                                                                                                :method "Boil" :ingredients [] :inspirations []}}
                                                                          :errors []}}]))
        after-unsaved-edit (event-db second-saved-db [::events/set-name "Unsaved edit"])
        discarded-db (event-db after-unsaved-edit [::events/discard])]
    (is (= "First save" (get-in first-saved-db [:baseline :name])))
    (is (= :saving (:status second-saving-db)))
    (is (= "Second save" (get-in second-saved-db [:baseline :name])))
    (is (= "Unsaved edit" (get-in after-unsaved-edit [:form :name])))
    (is (= "Second save" (get-in discarded-db [:form :name])))
    (is (= (:baseline second-saved-db) (:form discarded-db)))))
