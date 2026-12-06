(ns recipes-edit.events
  (:require [clojure.string :as str]
            [clojure.walk :as walk]
            [re-frame.core :as rf]
            [re-graph.core :as re-graph]
            [recipes-edit.model :as model])
  (:require-macros [recipes-edit.graphql :refer [operation]]))

(def recipe-query (operation "RecipeById"))
(def create-mutation (operation "CreateRecipe"))
(def update-mutation (operation "UpdateRecipe"))
(def service-online-query (operation "ServiceOnline"))
(def capabilities-query (operation "MyCapabilities"))

(defn initial-db [route]
  {:route route
   :status (if (= :edit (:page route)) :loading :idle)
   :authorization :loading
   :form (model/blank-form)
   :baseline (model/blank-form)
   :name-error? false
   :name-errors []
   :inspiration-errors {}
   :pending-save? false
   :unresolved-saved-fields #{}
   :inspirations-conflict? false
   :ingredient-errors {}
   :ingredient-structure-version 0
   :inspirations-online nil
   :save-failed? false
   :unknown-write? false
   :feedback nil})

(defn initialize-db [db route]
  (merge db (initial-db route)))

(defn normalize-response [response]
  (walk/keywordize-keys
   (cond
     (string? response) (js->clj (js/JSON.parse response))
     (map? response) response
     :else (js->clj response))))

(defn- authorization-state [errors]
  (let [extensions (:extensions (first errors))]
    (case (:code extensions)
      "maintenance-mode" :maintenance
      "authentication-required" :authentication-required
      "invalid-credentials" :authentication-required
      "forbidden" :forbidden
      (case (:status extensions)
        401 :authentication-required
        403 :forbidden
        nil))))

(defn- optional-inspirations-errors? [errors]
  (and (seq errors)
       (every? (fn [{:keys [extensions path]}]
                 (and (contains? #{502 503 504} (:status extensions))
                      (= "inspirations" (:service extensions))
                      (= ["recipe" "inspirations"] path)))
               errors)))

(defn- partial-write [errors]
  (some (fn [{:keys [extensions]}]
          (let [{:keys [recipeId completedSteps]} extensions]
            (when (and (string? recipeId) (seq completedSteps))
              {:recipe-id recipeId
               :completed-steps completedSteps})))
        errors))

(defn- unknown-write-outcome? [errors]
  (some #(= "unknown" (get-in % [:extensions :outcome])) errors))

(defn- completed-steps-message [steps]
  (str/join " "
            (map (fn [step]
                   (case step
                     "recipe-created" "Das Rezept wurde erstellt."
                     "inspirations-updated" "Die Inspirationen wurden gespeichert."
                     (str "Abgeschlossener Schritt: " step ".")))
                 steps)))

(defn- partial-write-message [creating? steps]
  (str (completed-steps-message steps)
       (cond
         (and creating? (= #{"recipe-created"} (set steps)))
         " Die Inspirationen wurden nicht gespeichert."

         (and (not creating?) (= #{"inspirations-updated"} (set steps)))
         " Die Änderungen am Rezept wurden nicht gespeichert."

         :else "")
       " Deine Eingaben bleiben zur Korrektur und zum erneuten Speichern erhalten."))

(defn- trim-unicode-whitespace [value]
  (str/replace value (js/RegExp. "^\\p{White_Space}+|\\p{White_Space}+$" "gu") ""))

(rf/reg-fx
 ::replace-url
 (fn [url]
   (when-let [history (.-history js/window)]
     (.replaceState history #js {} "" url))))

(defn- clear-saved-feedback-when-dirty [db]
  (if (and (= :success (get-in db [:feedback :kind]))
           (model/dirty? (:form db) (:baseline db)))
    (assoc db :feedback nil)
    db))

(defn- confirmed-inspirations-read? [recipe errors]
  (and (some? (:inspirations recipe))
       (not-any? #(= "inspirations" (second (:path %))) errors)))

(defn- inspirations-conflict? [db saved-form]
  (and (not (:inspirations-online db))
       (not= (get-in db [:form :inspirations]) (get-in db [:baseline :inspirations]))
       (not= (:inspirations saved-form) (get-in db [:baseline :inspirations]))
       (not= (:inspirations saved-form) (get-in db [:form :inspirations]))))

(defn- editing-blocked? [db]
  (contains? #{:saving :loading} (:status db)))

(defn- synchronized-save [db recipe inspirations-error]
  (let [saved-form (model/recipe->form recipe)
        input (model/form->input (:form db) {:inspirations-online (:inspirations-online db)})
        missing-written-inspirations? (and (contains? input :inspirations)
                                           (nil? (:inspirations recipe)))
        unconfirmed-inspirations? (and (contains? (:unresolved-saved-fields db) :inspirations)
                                       (not (contains? input :inspirations))
                                       (nil? (:inspirations recipe)))
        unsent-ingredients? (some #(and (str/blank? (:name %))
                                        (not (model/blank-ingredient? %)))
                                  (get-in db [:form :ingredients]))
        unsent-inspirations? (and (not (:inspirations-online db))
                                  (not= (get-in db [:form :inspirations])
                                        (get-in db [:baseline :inspirations])))
        form (cond-> saved-form
               unsent-ingredients?
               (assoc :ingredients (get-in db [:form :ingredients]))
               (or inspirations-error unsent-inspirations? unconfirmed-inspirations?
                   missing-written-inspirations?)
               (assoc :inspirations (get-in db [:form :inspirations])))
        baseline (cond-> saved-form
                   inspirations-error
                   (assoc :inspirations
                          (if (contains? input :inspirations)
                            (model/normalize-inspirations (map trim-unicode-whitespace (:inspirations input)))
                            (get-in db [:baseline :inspirations])))
                   unconfirmed-inspirations?
                   (assoc :inspirations (get-in db [:baseline :inspirations]))
                   missing-written-inspirations?
                   (assoc :inspirations (model/normalize-inspirations
                                         (map trim-unicode-whitespace (:inspirations input)))))]
    (cond-> {:form form
             :baseline baseline
             :ingredient-errors {}
             :unresolved-saved-fields (if unconfirmed-inspirations? #{:inspirations} #{})
             :feedback (cond
                         inspirations-error {:kind :error
                                             :message (str "The recipe was saved, but its inspirations could not be loaded. "
                                                           "Your entered inspirations are retained. "
                                                           (when unsent-ingredients?
                                                             "Ingredients without a name were not saved. ")
                                                           (model/error-message inspirations-error))}
                         unconfirmed-inspirations?
                         {:kind :error :message "The recipe was saved, but its inspirations could not be loaded. Your entered inspirations are retained."}
                         (and unsent-ingredients? unsent-inspirations?)
                         {:kind :error :message "The recipe was saved, but ingredients without a name and offline inspirations were not saved. Your entered values are retained."}
                         unsent-ingredients?
                         {:kind :error :message "The recipe was saved, but ingredients without a name were not saved. Your entered values are retained."}
                         (model/dirty? form baseline) {:kind :error
                                                       :message "The recipe was saved, but offline inspirations were not saved."}
                         :else {:kind :success :message "Gespeichert"})}
      (= (:ingredients form) (:ingredients saved-form))
      (assoc :ingredient-structure-version (inc (or (:ingredient-structure-version db) 0)))
      (confirmed-inspirations-read? recipe inspirations-error)
      (assoc :inspirations-online true
             :inspirations-conflict? (boolean (inspirations-conflict? db saved-form))))))

(defn- recover-nested-read [db recipe errors]
  (let [fields [:name :method :ingredients :inspirations]
        failed-fields (set (keep (fn [error]
                                   (let [field (second (:path error))]
                                     (when (string? field) (keyword field))))
                                 errors))
        unknown-path? (some (fn [error]
                              (let [field (second (:path error))]
                                (not (and (string? field)
                                          (contains? (set fields) (keyword field))))))
                            errors)
        saved-form (model/recipe->form recipe)
        input (model/form->input (:form db) {:inspirations-online (:inspirations-online db)})
        known-inspirations? (and (contains? input :inspirations)
                                 (or (contains? failed-fields :inspirations)
                                     (nil? (:inspirations recipe))))
        known-fields (if unknown-path?
                       #{}
                       (set (filter #(and (contains? recipe %)
                                          (or (not= % :inspirations) (some? (:inspirations recipe)))
                                          (not (contains? failed-fields %)))
                                    fields)))
        known-fields (cond-> known-fields known-inspirations? (conj :inspirations))
        baseline (merge (:baseline db) (select-keys saved-form known-fields))
        baseline (cond-> baseline
                   known-inspirations?
                   (assoc :inspirations
                          (model/normalize-inspirations
                           (map trim-unicode-whitespace (:inspirations input)))))]
    (cond-> {:baseline baseline
             :unresolved-saved-fields (set (remove known-fields fields))}
      (and (contains? known-fields :inspirations) (confirmed-inspirations-read? recipe errors))
      (assoc :inspirations-online true
             :inspirations-conflict? (boolean (inspirations-conflict? db saved-form))))))

(rf/reg-event-fx
 ::initialize
 (fn [{:keys [db]} [_ route]]
   (let [page (:page route)]
     {:db (initialize-db db route)
      :dispatch-n (cond-> [[::re-graph/query
                            {:id :my-capabilities
                             :query capabilities-query
                             :callback [::capabilities-loaded]}]]
                    (= page :edit)
                    (conj [::re-graph/query
                           {:id :recipe
                            :query recipe-query
                            :variables {:id (:id route)}
                            :callback [::recipe-loaded]}])
                    (= page :new)
                    (conj [::re-graph/query
                           {:id :service-online
                            :query service-online-query
                            :callback [::service-online-loaded]}]))})))

(rf/reg-event-db
 ::capabilities-loaded
 (fn [db [_ {:keys [response]}]]
   (let [{:keys [data errors]} (normalize-response response)]
     (cond
       (:maintenance data)
       (assoc db :authorization :maintenance)

       (seq errors)
       (assoc db
              :authorization (or (authorization-state errors) :error)
              :authorization-message (model/error-message errors))

       :else
       (let [capabilities (:myCapabilities data)]
         (assoc db
                :authorization (if (:canManageRecipes capabilities) :allowed
                                   (if (= "anonymous" (:role capabilities))
                                     :authentication-required
                                     :forbidden))
                :capabilities capabilities))))))

(rf/reg-event-db
 ::recipe-loaded
 (fn [db [_ {:keys [response]}]]
   (let [{:keys [data errors]} (normalize-response response)]
     (cond
       (:unknown-write? db)
       (let [available? (and (:recipe data) (empty? errors))
             warning "The save outcome is unknown and may still complete. Your draft is retained; check the saved recipe before retrying."
             detail (cond
                      (seq errors) (model/error-message errors)
                      (nil? (:recipe data)) "The saved recipe could not be loaded."
                      :else nil)]
         (cond-> (assoc db :status :outcome-unknown
                        :feedback {:kind :error :message (str warning (when detail (str " " detail)))})
           available? (assoc :baseline (model/recipe->form (:recipe data))
                             :inspirations-online (:inspirationsOnline data))))

       (and (seq errors) (not (optional-inspirations-errors? errors)))
       (assoc db :status :error :feedback {:kind :error :message (model/error-message errors)})
       (nil? (:recipe data)) (assoc db :status :not-found)
       :else (let [saved-form (model/recipe->form (:recipe data))
                   unresolved? (and (:save-failed? db) (seq errors))
                   form (cond-> saved-form
                          unresolved? (assoc :inspirations (get-in db [:form :inspirations])))
                   baseline (cond-> saved-form
                              unresolved? (assoc :inspirations (get-in db [:baseline :inspirations])))]
               (assoc db
                      :status (if unresolved? :outcome-unknown :idle)
                      :unresolved-saved-fields (if unresolved? #{:inspirations} #{})
                      :inspirations-conflict? false
                      :ingredient-errors {}
                      :ingredient-structure-version (inc (or (:ingredient-structure-version db) 0))
                      :inspirations-online (if (seq errors) false (:inspirationsOnline data))
                      :feedback (if (seq errors)
                                  {:kind :error
                                   :message (str (when (= :error (get-in db [:feedback :kind]))
                                                   (str (get-in db [:feedback :message]) "; "))
                                                 (model/error-message errors))}
                                  (:feedback db))
                      :form form
                      :baseline baseline))))))

(rf/reg-event-db
 ::service-online-loaded
 (fn [db [_ {:keys [response]}]]
   (let [{:keys [data errors]} (normalize-response response)]
     (if (seq errors)
       (assoc db :feedback {:kind :error :message (model/error-message errors)})
       (assoc db :inspirations-online (:inspirationsOnline data))))))

(rf/reg-event-db
 ::set-name
 (fn [db [_ value]]
   (if (editing-blocked? db)
     db
     (-> db
         (assoc-in [:form :name] value)
         (assoc :name-error? false :name-errors [])
         clear-saved-feedback-when-dirty))))

(rf/reg-event-db
 ::set-method
 (fn [db [_ value]]
   (if (editing-blocked? db)
     db
     (-> (assoc-in db [:form :method] value)
         clear-saved-feedback-when-dirty))))

(rf/reg-event-db
 ::set-inspiration
 (fn [db [_ index value]]
   (if (editing-blocked? db)
     db
     (-> (update-in db [:form :inspirations]
                    #(model/edit-inspiration % index value))
         (assoc :inspiration-errors {})
         clear-saved-feedback-when-dirty))))

(defn- edit-ingredient [db index ingredient control]
  (let [rows (assoc (get-in db [:form :ingredients]) index ingredient)
        indexes (vec (range (count rows)))
        normalized (if (model/blank-ingredient? (last rows))
                     rows
                     (conj rows model/blank-ingredient))
        old-errors (:ingredient-errors db)
        errors (reduce-kv
                (fn [result new-index old-index]
                  (let [row-errors (get old-errors old-index)
                        row-errors (if (= old-index index)
                                     (if (model/blank-ingredient? ingredient)
                                       nil
                                       (dissoc row-errors control))
                                     row-errors)]
                    (if (seq row-errors) (assoc result new-index row-errors) result)))
                {} indexes)]
    (-> db
        (assoc-in [:form :ingredients] normalized)
        (assoc :ingredient-errors errors)
        clear-saved-feedback-when-dirty)))

(rf/reg-event-db
 ::resolve-inspirations-conflict
 (fn [db [_ choice]]
   (if (or (editing-blocked? db)
           (not (:inspirations-conflict? db))
           (not (contains? #{:saved :draft} choice)))
     db
     (cond-> (assoc db :inspirations-conflict? false :feedback nil)
       (= choice :saved) (assoc-in [:form :inspirations] (get-in db [:baseline :inspirations]))))))

(rf/reg-event-db
 ::set-ingredient-name
 (fn [db [_ index value]]
   (if (editing-blocked? db)
     db
     (edit-ingredient db index (assoc (get-in db [:form :ingredients index]) :name value) :name))))

(rf/reg-event-db
 ::set-ingredient-amount-unit
 (fn [db [_ index value]]
   (if (editing-blocked? db)
     db
     (let [[amount unit optional] (model/parse-amount-unit value)]
       (edit-ingredient db index (assoc (get-in db [:form :ingredients index])
                                        :amount amount :unit unit :optional optional)
                        :amount-unit)))))

(rf/reg-event-db
 ::remove-ingredient
 (fn [db [_ index]]
   (if (editing-blocked? db)
     db
     (let [rows (get-in db [:form :ingredients])
           indexes (->> rows
                        (keep-indexed (fn [i row]
                                        (when (and (not= i index)
                                                   (not (model/blank-ingredient? row))) i)))
                        vec)
           errors (:ingredient-errors db)]
       (-> db
           (assoc-in [:form :ingredients] (conj (mapv #(nth rows %) indexes) model/blank-ingredient))
           (assoc :ingredient-errors
                  (reduce-kv (fn [result new-index old-index]
                               (if-let [row-errors (get errors old-index)]
                                 (assoc result new-index row-errors)
                                 result))
                             {} indexes))
           (update :ingredient-structure-version (fnil inc 0))
           clear-saved-feedback-when-dirty)))))

(rf/reg-event-fx
 ::save
 (fn [{:keys [db]} _]
   (let [status (:status db)]
     (if (or (not= :allowed (:authorization db))
             (:inspirations-conflict? db)
             (= :saving status)
             (= :loading status)
             (= :not-found status)
             (= :error status)
             (= :outcome-unknown status)
             (and (not (:pending-save? db))
                  (empty? (:unresolved-saved-fields db))
                  (not (model/dirty? (:form db) (:baseline db)))))
       {}
       (let [{:keys [page]} (:route db)
             request {:query (if (= :new page) create-mutation update-mutation)
                      :variables (cond-> {:input (model/form->input (:form db) {:inspirations-online (:inspirations-online db)})}
                                   (= :edit page) (assoc :id (get-in db [:route :id])))
                      :callback [::saved]}]
         {:db (assoc db :status :saving :name-error? false :name-errors [] :inspiration-errors {} :ingredient-errors {}
                     :submitted-ingredient-indexes (model/submitted-ingredient-indexes
                                                    (get-in db [:form :ingredients]))
                     :feedback nil :save-failed? false)
          :dispatch [::re-graph/mutate request]})))))

(rf/reg-event-fx
 ::saved
 (fn [{:keys [db]} [_ {:keys [response]}]]
   (let [{:keys [data errors]} (normalize-response response)
         creating? (= :new (get-in db [:route :page]))
         operation (if creating? :createRecipe :updateRecipe)
         recipe (get data operation)
         id (:id recipe)
         inspirations-error (when (and id (seq errors) (not (unknown-write-outcome? errors))
                                       (every? #(= [(name operation) "inspirations"] (:path %)) errors))
                              errors)
         read-errors? (and id (seq errors) (not (unknown-write-outcome? errors))
                           (every? #(and (= (name operation) (first (:path %)))
                                         (< 1 (count (:path %))))
                                   errors))]
     (cond
       inspirations-error
       (let [recovery (recover-nested-read db recipe errors)
             synchronized (synchronized-save db recipe inspirations-error)
             form (merge (:form synchronized)
                         (select-keys (:form db) (:unresolved-saved-fields recovery)))]
         (merge
          {:db (merge db synchronized recovery
                      {:status :idle
                       :form form
                       :pending-save? false
                       :route (if creating? (assoc (:route db) :page :edit :id id) (:route db))
                       :save-failed? true})}
          (when creating? {::replace-url (str "/edit/" id)})))

       read-errors?
       (let [recovery (recover-nested-read db recipe errors)]
         (merge
          {:db (merge db recovery
                      {:status :idle
                       :pending-save? false
                       :route (if creating? (assoc (:route db) :page :edit :id id) (:route db))
                       :save-failed? true
                       :feedback {:kind :error
                                  :message (str "The recipe was saved, but its saved values could not be loaded. "
                                                "Your entered values are retained. "
                                                (model/error-message errors))}})}
          (when creating? {::replace-url (str "/edit/" id)})))

       (seq errors)
       (if-let [authorization (when-not (let [{:keys [recipe-id completed-steps]} (partial-write errors)]
                                          (or (unknown-write-outcome? errors)
                                              (and creating? (some #{"recipe-created"} completed-steps))
                                              (and (= :edit (get-in db [:route :page]))
                                                   (= recipe-id (get-in db [:route :id]))
                                                   (some? recipe-id))))
                                (authorization-state errors))]
         {:db (assoc db
                     :status :idle
                     :authorization authorization
                     :authorization-message (model/error-message errors))}
         (let [{:keys [recipe-id completed-steps]} (partial-write errors)
               page (get-in db [:route :page])
               creating? (and (= :new page) (some #{"recipe-created"} completed-steps))
               updating? (and (= :edit page) (= recipe-id (get-in db [:route :id])))
               partial? (or creating? updating?)]
           (if (and partial? (not (unknown-write-outcome? errors)))
             (let [form (:form db)
                   input (model/form->input form)
                   saved-core (model/recipe->form
                               (-> input
                                   (update :name trim-unicode-whitespace)
                                   (update :ingredients
                                           #(mapv (fn [ingredient]
                                                    (reduce (fn [row field]
                                                              (if (contains? row field)
                                                                (update row field trim-unicode-whitespace)
                                                                row))
                                                            ingredient [:name :amount :unit]))
                                                  %))))
                   baseline (cond-> (:baseline db)
                              (some #{"recipe-created"} completed-steps)
                              (merge (select-keys saved-core [:name :method :ingredients]))
                              (some #{"inspirations-updated"} completed-steps)
                              (assoc :inspirations
                                     (model/normalize-inspirations
                                      (map trim-unicode-whitespace (:inspirations input)))))
                   {:keys [ingredient-errors message]}
                   (model/ingredient-validation-feedback errors (:ingredients form)
                                                         (:submitted-ingredient-indexes db) (:inspirations form))]
               (merge
                {:db (assoc db
                            :status :idle
                            :baseline baseline
                            :route (if creating? (assoc (:route db) :page :edit :id recipe-id) (:route db))
                            :name-error? (boolean (some model/name-validation-error? errors))
                            :name-errors (vec (model/name-validation-details errors))
                            :inspiration-errors (model/inspiration-validation-errors errors (:inspirations form))
                            :ingredient-errors ingredient-errors
                            :pending-save? true
                            :authorization (or (authorization-state errors) (:authorization db))
                            :authorization-message (when (authorization-state errors) (model/error-message errors))
                            :save-failed? true
                            :feedback {:kind :error
                                       :message (str (partial-write-message creating? completed-steps)
                                                     (when message (str " " message)))})}
                (when creating? {::replace-url (str "/edit/" recipe-id)})))
             (if partial?
               (merge
                {:db (assoc db
                            :status :loading
                            :unknown-write? (boolean (unknown-write-outcome? errors))
                            :pending-save? false
                            :route (if creating?
                                     (assoc (:route db) :page :edit :id recipe-id)
                                     (:route db))
                            :save-failed? true
                            :authorization (or (authorization-state errors) (:authorization db))
                            :authorization-message (when (authorization-state errors) (model/error-message errors))
                            :feedback {:kind :error
                                       :message (str (completed-steps-message completed-steps)
                                                     " Review the saved recipe before retrying. "
                                                     (model/error-message errors)
                                                     (when (unknown-write-outcome? errors)
                                                       " The remaining write has an unknown outcome and may still complete."))})
                 :dispatch [::re-graph/query
                            {:id :recipe
                             :query recipe-query
                             :variables {:id recipe-id}
                             :callback [::recipe-loaded]}]}
                (when creating? {::replace-url (str "/edit/" recipe-id)}))
               (if (unknown-write-outcome? errors)
                 (if (= :edit page)
                   {:db (assoc db
                               :status :loading
                               :unknown-write? true
                               :pending-save? false
                               :save-failed? true
                               :authorization (or (authorization-state errors) (:authorization db))
                               :authorization-message (when (authorization-state errors) (model/error-message errors))
                               :feedback {:kind :error
                                          :message "The save outcome is unknown. The recipe is being reloaded; review its saved state before retrying."})
                    :dispatch [::re-graph/query
                               {:id :recipe
                                :query recipe-query
                                :variables {:id (get-in db [:route :id])}
                                :callback [::recipe-loaded]}]}
                   {:db (assoc db
                               :status :outcome-unknown
                               :unknown-write? true
                               :pending-save? false
                               :save-failed? true
                               :authorization (or (authorization-state errors) (:authorization db))
                               :authorization-message (when (authorization-state errors) (model/error-message errors))
                               :feedback {:kind :error
                                          :message "The save outcome is unknown; the recipe may already exist. Do not retry until you have checked the recipe overview."})})
                 (let [name-error? (boolean (some model/name-validation-error? errors))
                       inspirations (get-in db [:form :inspirations])
                       {:keys [ingredient-errors message]}
                       (model/ingredient-validation-feedback
                        errors (get-in db [:form :ingredients]) (:submitted-ingredient-indexes db) inspirations)]
                   {:db (assoc db :status :idle
                               :name-error? name-error?
                               :name-errors (vec (model/name-validation-details errors))
                               :inspiration-errors (model/inspiration-validation-errors errors inspirations)
                               :ingredient-errors ingredient-errors
                               :save-failed? true
                               :feedback (when message {:kind :error :message message}))}))))))

       creating?
       (if id
         (let [synchronized (synchronized-save db recipe nil)]
           {:db (merge db synchronized
                       {:status :idle
                        :name-error? false :name-errors []
                        :pending-save? false
                        :route (assoc (:route db) :page :edit :id id)
                        :save-failed? (boolean (seq (:unresolved-saved-fields synchronized)))})
            ::replace-url (str "/edit/" id)})
         {:db (assoc db :status :idle
                     :save-failed? true
                     :feedback {:kind :error :message "no recipe created"})})

       id
       (let [synchronized (synchronized-save db recipe nil)]
         {:db (merge db synchronized
                     {:status :idle :name-error? false :name-errors [] :pending-save? false
                      :save-failed? (boolean (seq (:unresolved-saved-fields synchronized)))})})

       :else
       {:db (assoc db :status :idle
                   :save-failed? true
                   :feedback {:kind :error :message "Save failed"})}))))

(rf/reg-event-db
 ::discard
 (fn [db _]
   (if (or (editing-blocked? db) (contains? #{:loading :outcome-unknown} (:status db)))
     db
     (let [unresolved (:unresolved-saved-fields db)]
       (assoc db
              :form (merge (:baseline db) (select-keys (:form db) unresolved))
              :name-error? false :name-errors []
              :inspiration-errors {}
              :ingredient-errors {}
              :ingredient-structure-version (inc (or (:ingredient-structure-version db) 0))
              :inspirations-conflict? false
              :pending-save? false
              :save-failed? (boolean (seq unresolved))
              :feedback (when (seq unresolved) (:feedback db)))))))
