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

(deftest save-attempts-are-distinguishable-even-with-identical-errors
  (let [db {:status :idle :authorization :allowed :route {:page :new}
            :form (assoc (model/blank-form) :method "Stir")
            :baseline (model/blank-form)}
        first-attempt (event-db db [::events/save])
        failed (event-db first-attempt [::events/saved
                                        {:response {:errors [{:message "Save failed"}]}}])
        retry (event-db failed [::events/save])]
    (is (= 1 (:save-attempt first-attempt)))
    (is (= 2 (:save-attempt retry)))
    (is (= (:form db) (:form retry)))))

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
                    :extensions {:code "required-field" :errors [{:argumentName "value" :pointer "/name" :detail "Required"}]}}]}
         (events/normalize-response
          {"data" {"createRecipe" nil}
           "errors" [{"message" "Missing field value for name"
                      "extensions" {"code" "required-field" "errors" [{"argumentName" "value" "pointer" "/name" "detail" "Required"}]}}]}))))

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
    (is (empty? (:unresolved-saved-fields next-db)))
    (is (= (:form next-db) (:baseline next-db)))))

(deftest recipe-loaded-recognizes-structured-upstream-outages
  (doseq [status [502 503 504]]
    (let [db {:status :loading :route {:page :edit :id "123"}}
          error {:message "Backend failed"
                 :path ["recipe" "inspirations"]
                 :extensions {:code "storage-error" :status status :service "inspirations"}}
          response {:data {:recipe {:id "123" :name "Soup" :ingredients [] :inspirations nil}
                           :inspirationsOnline true}
                    :errors [error]}
          loaded (event-db db [::events/recipe-loaded {:response response}])]
      (is (= :idle (:status loaded)))
      (is (false? (:inspirations-online loaded)))
      (doseq [invalid [(assoc-in error [:extensions :service] "images")
                       (assoc error :path ["recipe" "name"])
                       (assoc-in error [:extensions :status] 500)]]
        (is (= :error (:status (event-db db [::events/recipe-loaded
                                             {:response (assoc response :errors [invalid])}]))))))))

(deftest unknown-save-outcome-with-inspirations-outage-preserves-draft-and-blocks-retry
  (let [form (assoc (model/blank-form) :name "Edited" :inspirations ["https://draft.example" ""])
        baseline (assoc (model/blank-form) :name "Soup" :inspirations ["https://old.example" ""])
        db {:status :saving :authorization :allowed
            :route {:page :edit :id "123"} :form form :baseline baseline}
        unknown (event-effects db [::events/saved
                                   {:response {:errors [{:message "Timeout"
                                                         :extensions {:outcome "unknown"}}]}}])
        loaded (event-db (:db unknown) [::events/recipe-loaded
                                        {:response {:data {:recipe {:id "123" :name "Saved"
                                                                    :method nil :ingredients [] :inspirations nil}
                                                           :inspirationsOnline false}
                                                    :errors [{:message "Inspirations unavailable"
                                                              :path ["recipe" "inspirations"]
                                                              :extensions {:code "service-unavailable" :status 503
                                                                           :service "inspirations"}}]}}])]
    (is (= ::re-graph/query (first (:dispatch unknown))))
    (is (= :outcome-unknown (:status loaded)))
    (is (= "Saved" (get-in loaded [:form :name])))
    (is (= (:inspirations form) (get-in loaded [:form :inspirations])))
    (is (= (:inspirations baseline) (get-in loaded [:baseline :inspirations])))
    (is (= {} (event-effects loaded [::events/save])))
    (let [discarded (event-db loaded [::events/discard])]
      (is (= (:inspirations form) (get-in discarded [:form :inspirations])))
      (is (= {} (event-effects discarded [::events/save]))))))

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
                      :name "\u0085  Soup  \u0085"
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

(deftest successful-save-normalizes-submitted-ingredient-rows
  (doseq [[page operation] [[:new :createRecipe] [:edit :updateRecipe]]]
    (let [form (assoc (model/blank-form) :name "Soup"
                      :ingredients [{:name " Pepper " :amount " 2 " :unit " g " :optional false}
                                    {:name "Salt" :amount "1" :unit "tl" :optional true}
                                    model/blank-ingredient])
          recipe {:id "321" :name "Soup" :method nil
                  :ingredients [{:name "Pepper" :amount "2" :unit "g" :optional false}
                                {:name "Salt" :amount "1" :unit "tl" :optional true}]
                  :inspirations []}
          db {:status :saving :route {:page page :id "321"} :form form
              :baseline (model/blank-form) :inspirations-online true :pending-save? true}
          saved (event-db db [::events/saved {:response {:data {operation recipe}}}])
          discarded (event-db saved [::events/discard])]
      (is (= (:ingredients (model/recipe->form recipe)) (get-in saved [:form :ingredients])) (str page))
      (is (= (:ingredients (model/recipe->form recipe)) (get-in saved [:baseline :ingredients])) (str page))
      (is (not (model/dirty? (:form saved) (:baseline saved))) (str page))
      (is (false? (:pending-save? saved)) (str page))
      (is (= :success (get-in saved [:feedback :kind])) (str page))
      (is (= (:baseline saved) (:form discarded)) (str page)))))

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
          form (assoc baseline :name "  Soup  "
                      :ingredients [{:name "Salt" :amount "2" :unit "g" :optional false}
                                    model/blank-ingredient]
                      :inspirations [" https://example.com " ""])
          db {:status :saving :route {:page page :id "321"} :form form
              :baseline baseline :inspirations-online true :pending-save? true}
          effects (event-effects db [::events/saved
                                     {:response {:data {operation {:id "321" :name "Soup"
                                                                   :method nil
                                                                   :ingredients [{:name "Salt" :amount "2" :unit "g" :optional false}]
                                                                   :inspirations nil}}
                                                 :errors [{:message "Inspirations unavailable"
                                                           :path [(name operation) "inspirations"]}]}}])
          saved (:db effects)]
      (is (= "Soup" (get-in saved [:form :name])) (str page))
      (is (= (:inspirations form) (get-in saved [:form :inspirations])) (str page))
      (is (= (:ingredients form) (get-in saved [:form :ingredients])) (str page))
      (is (= (:ingredients form) (get-in saved [:baseline :ingredients])) (str page))
      (is (= "Soup" (get-in saved [:baseline :name])) (str page))
      (is (= ["https://example.com" ""] (get-in saved [:baseline :inspirations])) (str page))
      (is (false? (:pending-save? saved)) (str page))
      (is (model/dirty? (:form saved) (:baseline saved)) (str page))
      (is (= ["https://example.com" ""]
             (get-in (event-db saved [::events/discard]) [:form :inspirations])) (str page))
      (is (= {:page :edit :id "321"} (:route saved)) (str page))
      (is (true? (:save-failed? saved)) (str page))
      (is (re-find #"recipe was saved" (get-in saved [:feedback :message])) (str page))
      (is (= (when (= :new page) "/edit/321") (::events/replace-url effects)) (str page))
      (is (= events/update-mutation (get-in (event-effects (assoc saved :authorization :allowed)
                                                           [::events/save])
                                            [:dispatch 1 :query])) (str page)))))

(deftest nested-read-failure-does-not-mark-offline-inspirations-saved
  (let [baseline (assoc (model/blank-form) :name "Soup" :inspirations ["https://old.example" ""])
        form (assoc baseline :inspirations ["https://new.example" ""])
        saved (event-db {:status :saving :route {:page :edit :id "321"}
                         :form form :baseline baseline :inspirations-online false :pending-save? true}
                        [::events/saved
                         {:response {:data {:updateRecipe {:id "321" :name "Soup" :method nil
                                                           :ingredients [] :inspirations nil}}
                                     :errors [{:message "Unavailable"
                                               :path ["updateRecipe" "inspirations"]}]}}])]
    (is (= (:inspirations form) (get-in saved [:form :inspirations])))
    (is (= (:inspirations baseline) (get-in saved [:baseline :inspirations])))
    (is (= #{:inspirations} (:unresolved-saved-fields saved)))
    (is (model/dirty? (:form saved) (:baseline saved)))
    (is (false? (:pending-save? saved)))))

(deftest offline-inspirations-remain-unresolved-until-confirmed
  (let [baseline (assoc (model/blank-form) :name "Soup" :method "Old"
                        :inspirations ["https://old.example" ""])
        form (assoc baseline :method "Entered" :inspirations ["https://entered.example" ""])
        db {:status :saving :route {:page :edit :id "321"} :authorization :allowed
            :form form :baseline baseline :inspirations-online false}
        first-read (event-db db [::events/saved
                                 {:response {:data {:updateRecipe {:id "321" :name "Soup" :method nil
                                                                   :ingredients [] :inspirations nil}}
                                             :errors [{:message "Method unavailable" :path ["updateRecipe" "method"]}
                                                      {:message "Inspirations unavailable" :path ["updateRecipe" "inspirations"]}]}}])
        request (event-effects first-read [::events/save])
        second-read (event-db (:db request) [::events/saved
                                             {:response {:data {:updateRecipe {:id "321" :name "Soup" :method "Entered"
                                                                               :ingredients [] :inspirations nil}}
                                                         :errors [{:message "Inspirations unavailable"
                                                                   :path ["updateRecipe" "inspirations"]}]}}])
        discarded (event-db second-read [::events/discard])
        unconfirmed (event-db (assoc discarded :status :saving)
                              [::events/saved {:response {:data {:updateRecipe {:id "321" :name "Soup" :method "Entered"
                                                                                :ingredients [] :inspirations nil}}}}])
        unconfirmed-discard (event-db unconfirmed [::events/discard])
        confirmed (event-db (assoc unconfirmed-discard :status :saving)
                            [::events/saved {:response {:data {:updateRecipe {:id "321" :name "Soup" :method "Entered"
                                                                              :ingredients []
                                                                              :inspirations [{:url "https://confirmed.example"}]}}}}])
        keep-draft (event-db confirmed [::events/resolve-inspirations-conflict :draft])
        corrected (assoc-in keep-draft [:form :inspirations] ["https://corrected.example" ""])
        retry (event-effects corrected [::events/save])
        retried (event-db (:db retry)
                          [::events/saved {:response {:data {:updateRecipe {:id "321" :name "Soup" :method "Entered"
                                                                            :ingredients []
                                                                            :inspirations [{:url "https://corrected.example"}]}}}}])]
    (is (= #{:method :inspirations} (:unresolved-saved-fields first-read)))
    (is (false? (:inspirations-online first-read)))
    (is (not (contains? (get-in request [:dispatch 1 :variables :input]) :inspirations)))
    (is (= #{:inspirations} (:unresolved-saved-fields second-read)))
    (is (false? (:inspirations-online second-read)))
    (is (= (:inspirations form) (get-in second-read [:form :inspirations])))
    (is (= (:inspirations baseline) (get-in second-read [:baseline :inspirations])))
    (is (= (:inspirations form) (get-in discarded [:form :inspirations])))
    (is (= #{:inspirations} (:unresolved-saved-fields unconfirmed)))
    (is (false? (:inspirations-online unconfirmed)))
    (is (= (:inspirations baseline) (get-in unconfirmed [:baseline :inspirations])))
    (is (= (:inspirations form) (get-in unconfirmed-discard [:form :inspirations])))
    (is (= #{} (:unresolved-saved-fields confirmed)))
    (is (true? (:inspirations-online confirmed)))
    (is (:inspirations-conflict? confirmed))
    (is (= {} (event-effects confirmed [::events/save])))
    (is (= (:inspirations form) (get-in confirmed [:form :inspirations])))
    (is (= ["https://confirmed.example" ""] (get-in confirmed [:baseline :inspirations])))
    (is (= ["https://confirmed.example" ""]
           (get-in (event-db confirmed [::events/discard]) [:form :inspirations])))
    (is (= ["https://confirmed.example" ""]
           (get-in (event-db confirmed [::events/resolve-inspirations-conflict :saved]) [:form :inspirations])))
    (is (= (:inspirations form) (get-in keep-draft [:form :inspirations])))
    (is (= ["https://corrected.example"]
           (get-in retry [:dispatch 1 :variables :input :inspirations])))
    (is (= ["https://corrected.example" ""] (get-in retried [:baseline :inspirations])))
    (is (not (model/dirty? (:form retried) (:baseline retried))))))

(deftest successful-inspirations-read-with-another-field-error-restores-availability
  (let [baseline (assoc (model/blank-form) :name "Soup" :inspirations ["https://old.example" ""])
        form (assoc baseline :inspirations ["https://draft.example" ""])
        saved (event-db {:status :saving :route {:page :edit :id "321"} :authorization :allowed
                         :form form :baseline baseline :inspirations-online false
                         :unresolved-saved-fields #{:inspirations}}
                        [::events/saved
                         {:response {:data {:updateRecipe {:id "321" :name "Soup" :method nil
                                                           :ingredients [] :inspirations [{:url "https://confirmed.example"}]}}
                                     :errors [{:message "Method unavailable" :path ["updateRecipe" "method"]}]}}])
        resolved (event-db saved [::events/resolve-inspirations-conflict :draft])
        retry (event-effects resolved [::events/save])]
    (is (true? (:inspirations-online saved)))
    (is (= #{:method} (:unresolved-saved-fields saved)))
    (is (:inspirations-conflict? saved))
    (is (= (:inspirations form) (get-in saved [:form :inspirations])))
    (is (= ["https://confirmed.example" ""] (get-in saved [:baseline :inspirations])))
    (is (= ["https://draft.example"] (get-in retry [:dispatch 1 :variables :input :inspirations])))))

(deftest unresolved-recovery-survives-later-auth-and-validation-errors
  (let [form (assoc (model/blank-form) :name "Soup"
                    :ingredients [{:name "Salt" :amount "" :unit "" :optional false}
                                  model/blank-ingredient])
        db {:status :saving :route {:page :edit :id "321"} :authorization :allowed
            :form form :baseline form :pending-save? false
            :inspirations-online true :unresolved-saved-fields #{:ingredients}}]
    (doseq [[code status expected] [["authentication-required" 401 :authentication-required]
                                    ["forbidden" 403 :forbidden]
                                    ["maintenance-mode" 503 :maintenance]]]
      (let [denied (event-db db [::events/saved
                                 {:response {:errors [{:message "Denied"
                                                       :extensions {:code code :status status}}]}}])]
        (is (= expected (:authorization denied)))
        (is (= form (:form denied)))
        (is (= #{:ingredients} (:unresolved-saved-fields denied)))
        (is (= {} (event-effects denied [::events/save])))))
    (let [invalid (event-db db [::events/saved
                                {:response {:errors [{:message "Invalid"
                                                      :extensions {:code "schema-validation-failed"
                                                                   :errors [{:argumentName "value" :pointer "/name" :detail "Required"}]}}]}}])
          discarded (event-db invalid [::events/discard])]
      (is (:name-error? invalid))
      (is (nil? (:feedback invalid)))
      (is (= ["Required"] (:name-errors invalid)))
      (is (= #{:ingredients} (:unresolved-saved-fields discarded)))
      (is (= (:ingredients form) (get-in discarded [:form :ingredients])))
      (is (= events/update-mutation
             (get-in (event-effects discarded [::events/save]) [:dispatch 1 :query]))))))

(deftest retry-with-non-inspiration-read-error-discards-only-confirmed-values
  (let [form (assoc (model/blank-form) :name "Soup" :method "Original"
                    :ingredients [{:name "Salt" :amount "" :unit "" :optional false}
                                  model/blank-ingredient]
                    :inspirations ["https://" ""])
        initial {:status :saving :route {:page :new} :authorization :allowed
                 :form form :baseline (model/blank-form) :inspirations-online true}
        partial (event-db initial [::events/saved
                                   {:response {:errors [{:message "Invalid URL"
                                                         :extensions {:recipeId "321"
                                                                      :completedSteps ["recipe-created"]
                                                                      :outcome "partial"}}]}}])
        corrected (-> partial
                      (assoc-in [:form :name] "Updated")
                      (assoc-in [:form :method] "Changed")
                      (assoc-in [:form :inspirations] ["https://example.com" ""]))
        request (event-effects corrected [::events/save])
        saved (event-db (:db request) [::events/saved
                                       {:response {:data {:updateRecipe {:id "321"
                                                                         :name "Updated"
                                                                         :method "Changed"
                                                                         :ingredients nil
                                                                         :inspirations [{:url "https://example.com"}]}}
                                                   :errors [{:message "Ingredient read failed"
                                                             :path ["updateRecipe" "ingredients" 0 "name"]}]}}])
        edited (-> saved
                   (assoc-in [:form :name] "Draft")
                   (assoc-in [:form :method] "Draft method")
                   (assoc-in [:form :ingredients 0 :name] "Draft ingredient"))
        discarded (event-db edited [::events/discard])]
    (is (= events/update-mutation (get-in request [:dispatch 1 :query])))
    (is (= "321" (get-in request [:dispatch 1 :variables :id])))
    (is (= (:form corrected) (:form saved)))
    (is (= #{"ingredients"} (set (map name (:unresolved-saved-fields saved)))))
    (is (false? (:pending-save? saved)))
    (is (= "Updated" (get-in saved [:baseline :name])))
    (is (= "Changed" (get-in saved [:baseline :method])))
    (is (= ["https://example.com" ""] (get-in saved [:baseline :inspirations])))
    (is (= "Updated" (get-in discarded [:form :name])))
    (is (= "Changed" (get-in discarded [:form :method])))
    (is (= "Draft ingredient" (get-in discarded [:form :ingredients 0 :name])))
    (is (= ["https://example.com" ""] (get-in discarded [:form :inspirations])))
    (is (re-find #"could not be loaded" (get-in discarded [:feedback :message])))
    (is (= events/update-mutation (get-in (event-effects discarded [::events/save]) [:dispatch 1 :query])))))

(deftest nested-read-error-with-unknown-outcome-keeps-unknown-safety
  (let [db {:status :saving :route {:page :edit :id "321"} :authorization :allowed
            :form (assoc (model/blank-form) :name "Soup")
            :baseline (model/blank-form) :inspirations-online false}
        effects (event-effects db [::events/saved
                                   {:response {:data {:updateRecipe {:id "321"
                                                                     :inspirations [{:url "https://example.com"}]}}
                                               :errors [{:message "Timeout"
                                                         :path ["updateRecipe" "method"]
                                                         :extensions {:outcome "unknown"}}]}}])]
    (is (= :loading (get-in effects [:db :status])))
    (is (= ::re-graph/query (first (:dispatch effects))))
    (is (false? (get-in effects [:db :inspirations-online])))
    (is (= (:form db) (get-in effects [:db :form])))))

(deftest mixed-nested-read-errors-retain-only-unresolved-fields
  (let [form (assoc (model/blank-form) :name "Soup" :method "Entered"
                    :inspirations [" https://example.com " ""])
        baseline (assoc (model/blank-form) :name "Old" :method "Old method")
        db {:status :saving :route {:page :edit :id "321"} :authorization :allowed
            :form form :baseline baseline :inspirations-online true}
        saved (event-db db [::events/saved
                            {:response {:data {:updateRecipe {:id "321" :name "Soup" :method nil
                                                              :ingredients [] :inspirations nil}}
                                        :errors [{:message "Method unavailable" :path ["updateRecipe" "method"]}
                                                 {:message "Inspirations unavailable" :path ["updateRecipe" "inspirations"]}]}}])
        discarded (event-db saved [::events/discard])]
    (is (= #{:method} (:unresolved-saved-fields saved)))
    (is (= "Soup" (get-in discarded [:form :name])))
    (is (= "Entered" (get-in discarded [:form :method])))
    (is (= ["https://example.com" ""] (get-in discarded [:form :inspirations])))
    (is (re-find #"Method unavailable" (get-in discarded [:feedback :message])))
    (is (re-find #"Inspirations unavailable" (get-in discarded [:feedback :message])))))

(deftest unrecognized-nested-error-does-not-invent-saved-values
  (let [form (assoc (model/blank-form) :name "Entered" :method "Entered method")
        baseline (assoc (model/blank-form) :name "Old" :method "Old method")
        saved (event-db {:status :saving :route {:page :edit :id "321"}
                         :form form :baseline baseline :inspirations-online false}
                        [::events/saved
                         {:response {:data {:updateRecipe {:id "321" :name "Unknown" :method nil
                                                           :ingredients nil :inspirations nil}}
                                     :errors [{:message "Unknown field failure"
                                               :path ["updateRecipe" "unexpected"]}]}}])
        discarded (event-db saved [::events/discard])]
    (is (= #{:name :method :ingredients :inspirations} (:unresolved-saved-fields saved)))
    (is (= form (:form discarded)))
    (is (= baseline (:baseline saved)))))

(deftest saved-event-partial-create-opens-the-confirmed-recipe
  (let [form (assoc (model/blank-form) :name "Soup" :inspirations ["https://" ""])
        db {:status :saving
            :route {:page :new}
            :authorization :allowed
            :inspirations-online true
            :form form
            :baseline (model/blank-form)}
        effects (event-effects db [::events/saved
                                   {:response {:data {:createRecipe nil}
                                               :errors [{:message "Invalid URL"
                                                         :extensions {:recipeId "321"
                                                                      :completedSteps ["recipe-created"]
                                                                      :outcome "partial"
                                                                      :code "invalid-url"
                                                                      :errors [{:argumentName "value" :pointer "/inspirations/0" :detail "Invalid URL"}]}}]}}])
        next-db (:db effects)]
    (is (= :idle (:status next-db)))
    (is (= {:page :edit :id "321"} (:route next-db)))
    (is (= form (:form next-db)))
    (is (= {0 ["Invalid URL"]} (:inspiration-errors next-db)))
    (is (true? (:save-failed? next-db)))
    (is (re-find #"Das Rezept wurde erstellt\. Die Inspirationen wurden nicht gespeichert\."
                 (get-in next-db [:feedback :message])))
    (is (nil? (:dispatch effects)))
    (is (= events/update-mutation (get-in (event-effects next-db [::events/save]) [:dispatch 1 :query])))
    (is (= "321" (get-in (event-effects next-db [::events/save]) [:dispatch 1 :variables :id])))
    (is (= "/edit/321" (::events/replace-url effects)))))

(deftest saved-event-partial-update-preserves-entered-state
  (let [form (assoc (model/blank-form) :method "changed" :inspirations ["https://example.com" ""])
        db {:status :saving
            :route {:page :edit :id "321"}
            :form form
            :baseline (model/blank-form)}
        effects (event-effects db [::events/saved
                                   {:response {:data {:updateRecipe nil}
                                               :errors [{:message "recipe update failed"
                                                         :extensions {:recipeId "321"
                                                                      :completedSteps ["inspirations-updated"]
                                                                      :outcome "partial"
                                                                      :code "schema-validation-failed"
                                                                      :errors [{:argumentName "value" :pointer "/name" :detail "Name required."}
                                                                               {:argumentName "value" :pointer "/method" :detail "Invalid method."}]}}]}}])
        next-db (:db effects)]
    (is (= :idle (:status next-db)))
    (is (= {:page :edit :id "321"} (:route next-db)))
    (is (= form (:form next-db)))
    (is (= (:inspirations form) (get-in next-db [:baseline :inspirations])))
    (is (model/dirty? (:form next-db) (:baseline next-db)))
    (is (:name-error? next-db))
    (is (re-find #"Die Inspirationen wurden gespeichert\. Die Änderungen am Rezept wurden nicht gespeichert\."
                 (get-in next-db [:feedback :message])))
    (is (re-find #"/method: Invalid method\." (get-in next-db [:feedback :message])))
    (is (nil? (:dispatch effects)))
    (is (nil? (::events/replace-url effects)))))

(deftest partial-create-can-retry-even-with-unchanged-inspirations
  (let [form (assoc (model/blank-form) :name "Soup")
        db {:status :saving :route {:page :new} :authorization :allowed
            :inspirations-online true :form form :baseline (model/blank-form)}
        next-db (event-db db [::events/saved
                              {:response {:errors [{:message "Inspirations unavailable"
                                                    :extensions {:recipeId "321"
                                                                 :completedSteps ["recipe-created"]
                                                                 :outcome "partial"}}]}}])
        request (get-in (event-effects next-db [::events/save]) [:dispatch 1])]
    (is (not (model/dirty? (:form next-db) (:baseline next-db))))
    (is (:pending-save? next-db))
    (is (= events/update-mutation (:query request)))
    (is (= "321" (get-in request [:variables :id])))
    (is (= [] (get-in request [:variables :input :inspirations])))))

(deftest partial-create-baseline-only-includes-normalized-submitted-core
  (let [form (assoc (model/blank-form)
                    :name "  Soup  "
                    :ingredients [{:name " Pepper " :amount "2" :unit "g" :optional false}
                                  {:name " Salt " :amount " 1 " :unit " tl " :optional true}
                                  model/blank-ingredient]
                    :inspirations ["https://" ""])
        db {:status :saving :route {:page :new} :authorization :allowed
            :inspirations-online true :form form :baseline (model/blank-form)}
        next-db (event-db db [::events/saved
                              {:response {:errors [{:message "Invalid inspiration"
                                                    :extensions {:recipeId "321"
                                                                 :completedSteps ["recipe-created"]
                                                                 :outcome "partial"}}]}}])
        discarded (event-db next-db [::events/discard])]
    (is (= form (:form next-db)))
    (is (= "Soup" (get-in next-db [:baseline :name])))
    (is (= [{:name "Pepper" :amount "2" :unit "g" :optional false}
            {:name "Salt" :amount "1" :unit "tl" :optional true}
            model/blank-ingredient]
           (get-in next-db [:baseline :ingredients])))
    (is (model/dirty? (:form next-db) (:baseline next-db)))
    (is (= (:baseline next-db) (:form discarded)))
    (is (= "Soup" (get-in discarded [:form :name])))
    (is (= [{:name "Pepper" :amount "2" :unit "g" :optional false}
            {:name "Salt" :amount "1" :unit "tl" :optional true}
            model/blank-ingredient]
           (get-in discarded [:form :ingredients])))
    (is (not (model/dirty? (:form discarded) (:baseline discarded))))))

(deftest partial-update-baseline-reflects-trimmed-saved-inspirations
  (let [form (assoc (model/blank-form)
                    :name "Same"
                    :inspirations ["\u0085https://example.com\u00a0" ""])
        baseline (assoc (model/blank-form) :name "Same")
        db {:status :saving :route {:page :edit :id "321"} :authorization :allowed
            :form form :baseline baseline}
        next-db (event-db db [::events/saved
                              {:response {:errors [{:message "Core update failed"
                                                    :extensions {:recipeId "321"
                                                                 :completedSteps ["inspirations-updated"]
                                                                 :outcome "partial"}}]}}])
        discarded (event-db next-db [::events/discard])]
    (is (= form (:form next-db)))
    (is (= ["https://example.com" ""] (get-in next-db [:baseline :inspirations])))
    (is (model/dirty? (:form next-db) (:baseline next-db)))
    (is (= ["https://example.com" ""] (get-in discarded [:form :inspirations])))
    (is (= "Same" (get-in discarded [:form :name])))
    (is (not (model/dirty? (:form discarded) (:baseline discarded))))))

(deftest partial-update-unknown-outcome-keeps-confirmed-step-feedback-and-retry
  (let [form (assoc (model/blank-form) :name "Draft"
                    :inspirations ["https://saved.example" ""])
        baseline (assoc (model/blank-form) :name "Soup")
        db {:status :saving :route {:page :edit :id "321"} :authorization :allowed
            :form form :baseline baseline}
        saved (event-effects db [::events/saved
                                 {:response {:errors [{:message "Core update unavailable"
                                                       :extensions {:recipeId "321"
                                                                    :completedSteps ["inspirations-updated"]
                                                                    :outcome "unknown"}}]}}])
        next-db (:db saved)
        retry (event-effects next-db [::events/save])]
    (is (= :idle (:status next-db)))
    (is (= form (:form next-db)))
    (is (re-find #"Die Inspirationen wurden gespeichert\."
                 (get-in next-db [:feedback :message])))
    (is (:pending-save? next-db))
    (is (= :allowed (:authorization next-db)))
    (is (= events/update-mutation (get-in retry [:dispatch 1 :query])))
    (is (= "321" (get-in retry [:dispatch 1 :variables :id])))))

(deftest inspiration-edits-clear-stale-errors-without-shifting-rows
  (let [db {:status :idle
            :form (assoc (model/blank-form) :inspirations ["bad" "other" ""])
            :baseline (model/blank-form)
            :inspiration-errors {0 ["Bad"] 1 ["Other"]}}
        next-db (event-db db [::events/set-inspiration 0 ""])]
    (is (= ["" "other" ""] (get-in next-db [:form :inspirations])))
    (is (= {} (:inspiration-errors next-db)))))

(deftest unknown-partial-outcome-keeps-confirmed-step-and-retry-path
  (let [db {:status :saving :authorization :allowed :route {:page :new} :pending-save? true
            :form (model/blank-form) :baseline (model/blank-form)}
        effects (event-effects db [::events/saved
                                   {:response {:errors [{:message "Timeout"
                                                         :extensions {:recipeId "321"
                                                                      :completedSteps ["recipe-created"]
                                                                      :outcome "unknown"}}]}}])]
    (is (= :idle (get-in effects [:db :status])))
    (is (= :edit (get-in effects [:db :route :page])))
    (is (nil? (:dispatch effects)))
    (is (re-find #"Das Rezept wurde erstellt\." (get-in effects [:db :feedback :message])))
    (is (get-in effects [:db :pending-save?]))
    (is (= events/update-mutation
           (get-in (event-effects (:db effects) [::events/save]) [:dispatch 1 :query])))))

(deftest partial-feedback-preserves-unrecognized-completed-steps
  (let [form (assoc (model/blank-form) :name "Soup" :inspirations ["https://example.com" ""])
        db {:status :saving :route {:page :edit :id "321"} :authorization :allowed
            :form form :baseline (model/blank-form) :inspirations-online true}
        saved (event-db db [::events/saved
                            {:response {:errors [{:message "Failed"
                                                  :extensions {:recipeId "321"
                                                               :completedSteps ["inspirations-updated" "future-step"]
                                                               :outcome "partial"}}]}}])]
    (is (:pending-save? saved))
    (is (= (:inspirations form) (get-in saved [:baseline :inspirations])))
    (is (re-find #"Die Inspirationen wurden gespeichert\." (get-in saved [:feedback :message])))
    (is (re-find #"Abgeschlossener Schritt: future-step\." (get-in saved [:feedback :message])))
    (is (not (re-find #"Änderungen am Rezept wurden nicht gespeichert" (get-in saved [:feedback :message]))))))

(deftest partial-errors-preserve-form-and-enforce-authorization
  (doseq [[code status expected] [["authentication-required" 401 :authentication-required]
                                  ["forbidden" 403 :forbidden]
                                  ["maintenance-mode" 503 :maintenance]]]
    (let [form (assoc (model/blank-form) :name "Soup" :inspirations ["https://" ""])
          db {:status :saving :route {:page :new} :authorization :allowed
              :form form :baseline (model/blank-form)}
          effects (event-effects db [::events/saved
                                     {:response {:errors [{:message "Not permitted"
                                                           :extensions {:code code :status status
                                                                        :recipeId "321"
                                                                        :completedSteps ["recipe-created"]
                                                                        :outcome "partial"}}]}}])
          next-db (:db effects)]
      (is (= expected (:authorization next-db)))
      (is (= form (:form next-db)))
      (is (= {:page :edit :id "321"} (:route next-db)))
      (is (re-find #"Das Rezept wurde erstellt\." (get-in next-db [:feedback :message])))
      (is (nil? (:dispatch effects)))
      (is (= {} (event-effects next-db [::events/save]))))))

(deftest partial-validation-retains-editable-unsaved-recipe-without-reload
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
        effects (event-effects saving [::events/saved
                                       {:response {:errors [{:message "invalid"
                                                             :extensions {:recipeId "321"
                                                                          :completedSteps ["inspirations-updated"]
                                                                          :code "schema-validation-failed"
                                                                          :errors [{:argumentName "value" :pointer "/name" :detail "required"}
                                                                                   {:argumentName "value" :pointer "/ingredients/0/name" :detail "required"}
                                                                                   {:argumentName "value" :pointer "/method" :detail "bad method"}]}}]}}])
        partial (:db effects)
        corrected (event-db partial [::events/set-ingredient-name 0 "Salt"])
        retry (event-effects corrected [::events/save])]
    (is (= :idle (:status partial)))
    (is (nil? (:dispatch effects)))
    (is (= form (:form partial)))
    (is (true? (:name-error? partial)))
    (is (= {0 {:name ["Zutat darf nicht leer sein. required"]}} (:ingredient-errors partial)))
    (is (= (assoc baseline :inspirations ["https://new.example" ""]) (:baseline partial)))
    (is (re-find #"Die Inspirationen wurden gespeichert" (get-in partial [:feedback :message])))
    (is (re-find #"/method: bad method" (get-in partial [:feedback :message])))
    (is (model/dirty? (:form partial) (:baseline partial)))
    (is (= "Salt" (get-in corrected [:form :ingredients 0 :name])))
    (is (= {} (:ingredient-errors corrected)))
    (is (= events/update-mutation (get-in retry [:dispatch 1 :query])))
    (is (= "321" (get-in retry [:dispatch 1 :variables :id])))))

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

(deftest maintenance-with-unknown-outcome-uses-the-existing-authorization-path
  (doseq [route [{:page :new} {:page :edit :id "321"}]]
    (let [form (assoc (model/blank-form) :name "Draft")
          db (assoc (events/initial-db route) :status :saving :authorization :allowed
                    :form form :baseline (model/blank-form))
          effects (event-effects db [::events/saved
                                     {:response {:errors [{:message "Maintenance"
                                                           :extensions {:code "maintenance-mode"
                                                                        :status 503
                                                                        :outcome "unknown"}}]}}])
          next-db (:db effects)]
      (is (= :maintenance (:authorization next-db)))
      (is (= form (:form next-db)))
      (is (= :idle (:status next-db)))
      (is (nil? (:dispatch effects)))
      (is (= {} (event-effects next-db [::events/save]))))))

(deftest unknown-update-reload-uses-the-authoritative-recipe-and-keeps-feedback
  (let [form (assoc (model/blank-form) :name "Draft" :method "Unsaved")
        db (assoc (events/initial-db {:page :edit :id "321"})
                  :status :saving :authorization :allowed :form form :baseline (model/blank-form))
        saved (event-effects db [::events/saved
                                 {:response {:errors [{:message "Maintenance"
                                                       :extensions {:code "maintenance-mode"
                                                                    :status 503
                                                                    :outcome "unknown"}}]}}])]
    (is (= :maintenance (get-in saved [:db :authorization])))
    (is (= :idle (get-in saved [:db :status])))
    (is (nil? (:dispatch saved)))
    (let [ordinary-db (assoc db :authorization :allowed)
          unknown (event-effects ordinary-db [::events/saved
                                              {:response {:data {:updateRecipe nil}
                                                          :errors [{:message "recipe service failed"
                                                                    :extensions {:code "downstream-request-failed"
                                                                                 :status 500
                                                                                 :service "recipes"
                                                                                 :outcome "unknown"}}]}}])
          loaded (event-db (:db unknown)
                           [::events/recipe-loaded
                            {:response {:data {:recipe {:id "321" :name "Stored"
                                                        :method nil :ingredients []}
                                               :inspirationsOnline true}}}])]
      (is (= :idle (:status loaded)))
      (is (= "Stored" (get-in loaded [:form :name])))
      (is (= (:form loaded) (:baseline loaded)))
      (is (re-find #"outcome is unknown" (get-in loaded [:feedback :message])))
      (is (= {} (event-effects loaded [::events/save]))))))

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
                                                                                 :errors [{:argumentName "value" :pointer "/name" :detail "Name fehlt"}]}}]}}])
        name-error-db (:db name-error-effects)
        multi-error-db (event-db db [::events/saved
                                     {:response {:data {:createRecipe nil}
                                                 :errors [{:message "Recipe validation failed."
                                                           :extensions {:code "schema-validation-failed"
                                                                        :errors [{:argumentName "value" :pointer "/name" :detail "Name fehlt"}
                                                                                 {:argumentName "value" :pointer "/ingredients/0/amount" :detail "Expected a string."}
                                                                                 {:argumentName "value" :pointer "/method" :detail "Invalid method."}]}}
                                                          {:message "Another failure"}]}}])
        gql-error-effects (event-effects db [::events/saved
                                             {:response {:data {:createRecipe nil}
                                                         :errors [{:message "Invalid ingredient"}]}}])
        gql-error-db (:db gql-error-effects)]
    (is (= form (:form name-error-db)))
    (is (= baseline (:baseline name-error-db)))
    (is (true? (:name-error? name-error-db)))
    (is (nil? (:feedback name-error-db)))
    (is (= ["Name fehlt"] (:name-errors name-error-db)))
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
                              :errors [{:argumentName "value" :pointer "/name" :detail "Name"}
                                       {:argumentName "value" :pointer "/ingredients/0/name" :detail "too short"}
                                       {:argumentName "value" :pointer "/ingredients/1/amount" :detail "bad amount"}
                                       {:argumentName "value" :pointer "/ingredients/1/unit" :detail "bad unit"}
                                       {:argumentName "value" :pointer "/ingredients/1/name" :detail "bad name"}
                                       {:argumentName "value" :pointer "/ingredients/7/name" :detail "unmapped"}
                                       {:argumentName "value" :pointer "/method" :detail "bad method"}]}}]
        failed (event-db saving [::events/saved {:response {:errors errors}}])]
    (is (= [0 2] (:submitted-ingredient-indexes saving)))
    (is (= form (:form failed)))
    (is (:name-error? failed))
    (is (= {0 {:name ["Zutat darf nicht leer sein. too short"]}
            2 {:name ["bad name"] :amount-unit ["bad amount" "bad unit"]}}
           (:ingredient-errors failed)))
    (is (= "/ingredients/7/name: unmapped; /method: bad method"
           (get-in failed [:feedback :message])))
    (is (= {2 {:name ["bad name"] :amount-unit ["bad amount" "bad unit"]}}
           (:ingredient-errors (event-db failed [::events/set-ingredient-name 0 "Carrot"]))))
    (is (= {0 {:name ["Zutat darf nicht leer sein. too short"]}
            2 {:name ["bad name"] :amount-unit ["bad amount" "bad unit"]}}
           (:ingredient-errors (event-db failed [::events/set-ingredient-amount-unit 0 "3 g"]))))
    (is (= {0 {:name ["bad name"] :amount-unit ["bad amount" "bad unit"]}}
           (:ingredient-errors (event-db failed [::events/remove-ingredient 0]))))
    (is (= {} (:ingredient-errors (event-db failed [::events/discard]))))))

(deftest mixed-validation-maps-both-ingredient-and-inspiration-errors
  (let [form (assoc (model/blank-form) :name "Soup"
                    :ingredients [{:name "" :amount "2" :unit "g" :optional false}
                                  model/blank-ingredient]
                    :inspirations ["bad" ""])
        db (assoc (events/initial-db {:page :new})
                  :authorization :allowed :inspirations-online true :form form)
        saving (:db (event-effects db [::events/save]))
        failed (event-db saving [::events/saved
                                 {:response {:errors [{:message "Invalid"
                                                       :extensions {:code "schema-validation-failed"
                                                                    :errors [{:argumentName "value" :pointer "/ingredients/0/name" :detail "required"}
                                                                             {:argumentName "value" :pointer "/method" :detail "bad method"}]}}
                                                      {:message "Invalid URL"
                                                       :extensions {:code "invalid-url"
                                                                    :errors [{:argumentName "value" :pointer "/inspirations/0" :detail "bad URL"}]}}]}}])]
    (is (= {0 {:name ["Zutat darf nicht leer sein. required"]}} (:ingredient-errors failed)))
    (is (= {0 ["bad URL"]} (:inspiration-errors failed)))
    (is (= "/method: bad method" (get-in failed [:feedback :message])))
    (is (= form (:form failed)))))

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
