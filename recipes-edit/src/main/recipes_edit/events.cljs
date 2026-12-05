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
   :inspirations-online nil
   :save-failed? false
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
                 (and (= "service-unavailable" (:code extensions))
                      (= 503 (:status extensions))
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

(defn- synchronized-save [db recipe inspirations-error]
  (let [saved-form (model/recipe->form recipe)
        unsent-inspirations? (and (not (:inspirations-online db))
                                  (not= (get-in db [:form :inspirations])
                                        (get-in db [:baseline :inspirations])))
        form (cond-> saved-form
               (or inspirations-error unsent-inspirations?)
               (assoc :inspirations (get-in db [:form :inspirations])))
        baseline (cond-> saved-form
                   inspirations-error (assoc :inspirations (get-in db [:baseline :inspirations])))]
    {:form form
     :baseline baseline
     :feedback (cond
                 inspirations-error {:kind :error
                                     :message (str "The recipe was saved, but its inspirations could not be loaded. "
                                                   "Your entered inspirations are retained. "
                                                   (model/error-message inspirations-error))}
                 (model/dirty? form baseline) {:kind :error
                                               :message "The recipe was saved, but offline inspirations were not saved."}
                 :else {:kind :success :message "Gespeichert"})}))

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
       (and (seq errors) (not (optional-inspirations-errors? errors)))
       (assoc db :status :error :feedback {:kind :error :message (model/error-message errors)})
       (nil? (:recipe data)) (assoc db :status :not-found)
       :else (let [form (model/recipe->form (:recipe data))]
               (assoc db
                      :status :idle
                      :inspirations-online (if (seq errors) false (:inspirationsOnline data))
                      :feedback (if (seq errors)
                                  {:kind :error
                                   :message (str (when (= :error (get-in db [:feedback :kind]))
                                                   (str (get-in db [:feedback :message]) "; "))
                                                 (model/error-message errors))}
                                  (:feedback db))
                      :form form
                      :baseline form))))))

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
   (if (= :saving (:status db))
     db
     (-> db
         (assoc-in [:form :name] value)
         (assoc :name-error? false)
         clear-saved-feedback-when-dirty))))

(rf/reg-event-db
 ::set-method
 (fn [db [_ value]]
   (if (= :saving (:status db))
     db
     (-> (assoc-in db [:form :method] value)
         clear-saved-feedback-when-dirty))))

(rf/reg-event-db
 ::set-inspiration
 (fn [db [_ index value]]
   (if (= :saving (:status db))
     db
     (-> (update-in db [:form :inspirations]
                    #(model/normalize-inspirations (assoc % index value)))
         clear-saved-feedback-when-dirty))))

(rf/reg-event-db
 ::set-ingredient-name
 (fn [db [_ index value]]
   (if (= :saving (:status db))
     db
     (-> (update-in db [:form :ingredients]
                    #(model/normalize-ingredients (assoc-in % [index :name] value)))
         clear-saved-feedback-when-dirty))))

(rf/reg-event-db
 ::set-ingredient-amount-unit
 (fn [db [_ index value]]
   (if (= :saving (:status db))
     db
     (let [[amount unit optional] (model/parse-amount-unit value)]
       (-> (update-in db [:form :ingredients]
                      #(model/normalize-ingredients
                        (assoc % index (assoc (get % index)
                                              :amount amount
                                              :unit unit
                                              :optional optional))))
           clear-saved-feedback-when-dirty)))))

(rf/reg-event-db
 ::remove-ingredient
 (fn [db [_ index]]
   (if (= :saving (:status db))
     db
     (-> (update-in db [:form :ingredients]
                    #(model/normalize-ingredients
                      (vec (concat (subvec % 0 index) (subvec % (inc index))))))
         clear-saved-feedback-when-dirty))))

(rf/reg-event-fx
 ::save
 (fn [{:keys [db]} _]
   (let [status (:status db)]
     (if (or (not= :allowed (:authorization db))
             (= :saving status)
             (= :loading status)
             (= :not-found status)
             (= :error status)
             (= :outcome-unknown status)
             (not (model/dirty? (:form db) (:baseline db))))
       {}
       (let [{:keys [page]} (:route db)
             request {:query (if (= :new page) create-mutation update-mutation)
                      :variables (cond-> {:input (model/form->input (:form db) {:inspirations-online (:inspirations-online db)})}
                                   (= :edit page) (assoc :id (get-in db [:route :id])))
                      :callback [::saved]}]
         {:db (assoc db :status :saving :name-error? false :feedback nil :save-failed? false)
          :dispatch [::re-graph/mutate request]})))))

(rf/reg-event-fx
 ::saved
 (fn [{:keys [db]} [_ {:keys [response]}]]
   (let [{:keys [data errors]} (normalize-response response)
         creating? (= :new (get-in db [:route :page]))
         operation (if creating? :createRecipe :updateRecipe)
         recipe (get data operation)
         id (:id recipe)
         inspirations-error (when (and id (seq errors)
                                       (every? #(= [(name operation) "inspirations"] (:path %)) errors))
                              errors)
         read-errors? (and id (seq errors)
                           (every? #(and (= (name operation) (first (:path %)))
                                         (< 1 (count (:path %))))
                                   errors))]
     (cond
       inspirations-error
       (merge
        {:db (merge db (synchronized-save db recipe inspirations-error)
                    {:status :idle
                     :route (if creating? (assoc (:route db) :page :edit :id id) (:route db))
                     :save-failed? true})}
        (when creating? {::replace-url (str "/edit/" id)}))

       read-errors?
       (merge
        {:db (assoc db :status :idle
                    :route (if creating? (assoc (:route db) :page :edit :id id) (:route db))
                    :save-failed? true
                    :feedback {:kind :error
                               :message (str "The recipe was saved, but its saved values could not be loaded. "
                                             "Your entered values are retained. "
                                             (model/error-message errors))})}
        (when creating? {::replace-url (str "/edit/" id)}))

       (seq errors)
       (if-let [authorization (authorization-state errors)]
         {:db (assoc db
                     :status :idle
                     :authorization authorization
                     :authorization-message (model/error-message errors))}
         (let [{:keys [recipe-id completed-steps]} (partial-write errors)
               page (get-in db [:route :page])
               creating? (and (= :new page) (some #{"recipe-created"} completed-steps))
               updating? (and (= :edit page) (= recipe-id (get-in db [:route :id])))
               partial? (or creating? updating?)]
           (if partial?
             (merge
              {:db (assoc db
                          :status :loading
                          :route (if creating?
                                   (assoc (:route db) :page :edit :id recipe-id)
                                   (:route db))
                          :save-failed? true
                          :feedback {:kind :error
                                     :message (str "Recipe " recipe-id
                                                   " has completed steps: "
                                                   (str/join ", " completed-steps)
                                                   ". Review the saved recipe before retrying. "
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
                             :save-failed? true
                             :feedback {:kind :error
                                        :message "The save outcome is unknown. The recipe is being reloaded; review its saved state before retrying."})
                  :dispatch [::re-graph/query
                             {:id :recipe
                              :query recipe-query
                              :variables {:id (get-in db [:route :id])}
                              :callback [::recipe-loaded]}]}
                 {:db (assoc db
                             :status :outcome-unknown
                             :save-failed? true
                             :feedback {:kind :error
                                        :message "The save outcome is unknown; the recipe may already exist. Do not retry until you have checked the recipe overview."})})
               (let [name-error? (boolean (some model/name-validation-error? errors))
                     message (model/other-validation-message errors)]
                 {:db (assoc db :status :idle
                             :name-error? name-error?
                             :save-failed? true
                             :feedback (when message {:kind :error :message message}))})))))

       creating?
       (if id
         {:db (merge db (synchronized-save db recipe nil)
                     {:status :idle
                      :name-error? false
                      :route (assoc (:route db) :page :edit :id id)
                      :save-failed? false})
          ::replace-url (str "/edit/" id)}
         {:db (assoc db :status :idle
                     :save-failed? true
                     :feedback {:kind :error :message "no recipe created"})})

       id
       {:db (merge db (synchronized-save db recipe nil)
                   {:status :idle :name-error? false :save-failed? false})}

       :else
       {:db (assoc db :status :idle
                   :save-failed? true
                   :feedback {:kind :error :message "Save failed"})}))))

(rf/reg-event-db
 ::discard
 (fn [db _]
   (if (= :saving (:status db))
     db
     (assoc db :form (:baseline db) :name-error? false :save-failed? false :feedback nil))))
