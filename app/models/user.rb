class User < ApplicationRecord
  has_secure_password
  has_many :sessions, dependent: :destroy

  normalizes :email_address, with: ->(e) { e.strip.downcase }

  validates :email_address, presence: true, uniqueness: true,
                            format: { with: URI::MailTo::EMAIL_REGEXP }

  # Rails 7.1+ の generates_token_for。
  # ブロックの戻り値（confirmed_at）がトークンに埋め込まれるため、
  # 確認済みになった瞬間に値が変わり、古いトークンは自動的に無効になる（ワンタイム）。
  generates_token_for :email_confirmation, expires_in: 24.hours do
    confirmed_at
  end

  def confirmed?
    confirmed_at.present?
  end

  def confirm!
    update!(confirmed_at: Time.current)
  end
end
