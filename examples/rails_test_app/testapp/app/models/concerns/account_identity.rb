# ログインIDとして使う属性の扱いをまとめる
module AccountIdentity
  extend ActiveSupport::Concern

  included do
    # email はログインIDなので、作成後は通常の更新経路では変更しない
    attr_readonly :email
  end
end
