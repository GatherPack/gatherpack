class Person < ApplicationRecord
  has_neat_id :per
  include CanBeHooked

  has_paper_trail versions: { class_name: "AuditLog" }
  belongs_to :user, optional: true
  has_many :memberships, dependent: :destroy
  has_many :membership_applications, dependent: :destroy
  has_many :teams, through: :memberships
  has_many :badge_assignments, dependent: :destroy
  has_many :badges, through: :badge_assignments
  has_many :checkins, dependent: :destroy
  has_many :events, through: :checkins
  has_many :tokens, as: :tokenable
  has_many :ledger_ownerships, dependent: :destroy, as: :owner
  has_many :time_clock_punches, dependent: :destroy
  has_many :calendar_notes, as: :noteable
  before_save :check_display_name
  accepts_nested_attributes_for :user
  has_one_attached :avatar
  attr_accessor :email

  # Leap-year sentinel stored in place of a student's real birth year, so the
  # birthday calendar keeps working (month/day) without capturing the year.
  STUDENT_BIRTHDAY_YEAR = 4

  # Default only: applies when a profile is created or (re)linked to a user,
  # so an admin's explicit un-check is never overridden. Registered before the
  # scrub so a defaulted student never stores PII, even on the first save.
  before_validation :default_student_flag, if: -> { new_record? || user_id_changed? }
  before_validation :scrub_student_pii

  def self.student_email_domain?(mail)
    domain = mail.to_s.downcase.split("@").last
    return false if domain.blank?
    Settings[:student_email_domains].to_s.downcase.split(",").map(&:strip).reject(&:empty?).include?(domain)
  end

  def self.ransackable_attributes(auth_object = nil)
    [ "address", "birthday", "created_at", "dietary_restrictions", "display_name", "first_name", "gender", "id", "last_name", "phone_number", "shirt_size", "updated_at", "user_id" ]
  end

  def self.ransackable_associations(auth_object = nil)
    [ "user", "tokens" ]
  end

  def admin?
    user&.admin
  end

  def architect?
    user&.architect
  end

  def manager?
    user&.admin || memberships.where(manager: true).any?
  end

  def roles
    roles = []
    roles << "admin" if user&.admin
    roles << "architect" if user&.architect
    roles << "manager" if memberships.where(manager: true).any?
    roles
  end

  def managed_teams
    user&.admin? ? Team.all : Team.joins(:memberships).where(memberships: { person_id: id, manager: true })
  end

  def managed_people
    user&.admin ? Person.all : Person.joins(:memberships).where(memberships: { team_id: managed_teams.select(:id) }).distinct
  end

  def can_manage(person)
    return true if user&.admin?
    return false if person.nil?
    all_managed_people.where(id: person.id).exists?
  end

  def all_teams
    Team.where(id: all_team_ids)
  end

  def all_team_ids
    direct_team_ids = teams.select(:id)
    managed_team_ids = memberships.where(manager: true).select(:team_id)
    descendant_ids = Team.where(id: managed_team_ids).flat_map(&:all_descendants).map(&:id)
    ancestor_ids = Team.where(id: direct_team_ids).flat_map(&:all_ancestors).map(&:id)
    direct_team_ids + descendant_ids + ancestor_ids
  end

  def all_ancestor_teams
    Team.where(id: all_ancestor_team_ids)
  end

  def all_ancestor_team_ids
    direct_team_ids = teams.select(:id)
    ancestor_ids = Team.where(id: direct_team_ids).flat_map(&:all_ancestors).map(&:id)
    direct_team_ids + ancestor_ids
  end

  def all_managed_teams
    return Team.all if user&.admin?
    managed_team_ids = memberships.where(manager: true).pluck(:team_id)
    descendant_ids = Team.where(id: managed_team_ids).flat_map(&:all_descendant_ids)
    Team.where(id: managed_team_ids + descendant_ids)
  end

  def all_managed_people
    Person.joins(:memberships)
      .where(memberships: { team_id: all_managed_teams.select(:id) })
      .distinct
  end

  def relationships
    Relationship.where(parent_id: id).or(Relationship.where(child_id: id))
  end

  def relatives(relationship_type = nil)
    r = relationships
    r = r.where(relationship_type: relationship_type) if relationship_type
    relative_ids = r.pluck(:parent_id, :child_id).flatten.uniq - [ id ]
    Person.where(id: relative_ids)
  end

  def distant_relatives(relationship_type = nil)
    visited = Set.new([ id ])
    to_visit = relatives.to_a
    matching_relatives = []

    while to_visit.any?
      person = to_visit.pop
      next if visited.include?(person.id)
      visited << person.id
      if relationship_type
        rels = Relationship.where(
          "(parent_id = :a AND child_id = :b) OR (parent_id = :b AND child_id = :a)",
          a: person.id, b: id
        ).where(relationship_type: relationship_type)
        matching_relatives << person if rels.exists?
      else
        matching_relatives << person
      end
      to_visit.concat(person.relatives(nil).reject { |r| visited.include?(r.id) })
    end

    matching_relatives.uniq
  end

  def ledger_ids
    LedgerOwnership.where(owner: self).pluck(:ledger_id)
  end

  def ledgers
    Ledger.where(id: ledger_ids)
  end

  def current_time_clock_periods
    all_current_time_clock_periods = TimeClockPeriod.where("start_time <= ? AND end_time >= ?", Time.now, Time.now)
    all_current_time_clock_periods.where(team_id: all_team_ids)
      .or(all_current_time_clock_periods.where(team_id: nil))
  end

  def identifier_name
    display_name.presence || name_from_parts.presence || id
  end

  def identifier_icon
    "user"
  end

  def avatar_512
    avatar.variant(resize_to_fill: [ 512, 512 ], format: :jpg) if avatar.attached?
  end

  def avatar_64
    avatar.variant(resize_to_fill: [ 64, 64 ], format: :jpg) if avatar.attached?
  end

  private

  def check_display_name
    self.display_name = name_from_parts if display_name.blank? && name_from_parts.present?
  end

  # The first and last names that are filled in, so a person with only one
  # of them still gets a display name.
  def name_from_parts
    [ first_name, last_name ].map { |part| part.to_s.strip }.compact_blank.join(" ")
  end

  # Students never store an address or a real birth year, whoever submits them.
  def scrub_student_pii
    return unless student?
    self.address = nil
    self.birthday = birthday.change(year: STUDENT_BIRTHDAY_YEAR) if birthday.present?
  end

  def default_student_flag
    return if student?
    self.student = true if Person.student_email_domain?(user&.email.presence || email.presence)
  end
end
